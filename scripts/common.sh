# shellcheck shell=bash
# Shared defaults, logging, temp-dir cleanup, HTTP retry, feed discovery,
# target mapping, version resolution, and APK indexing helpers for scripts/*.sh.

# Single source of truth for feed defaults (read by Makefile, scripts, and CI)
# shellcheck disable=SC2034
DEFAULT_OPENWRT_VERSION="25.12.6"
# shellcheck disable=SC2034
DEFAULT_TARGET="mediatek/filogic"
# shellcheck disable=SC2034
DEFAULT_KEEP_VERSIONS=5

# Shared temporary directory path and default curl retry flags
TMP_DIR=""
CURL_RETRY_OPTS=(--retry 3 --retry-delay 5)

# Print an informational message, optionally prefixed by LOG_PREFIX.
log() {
	if [ -n "${LOG_PREFIX:-}" ]; then
		printf '[%s] %s\n' "$LOG_PREFIX" "$*"
	else
		printf '%s\n' "$*"
	fi
}

# Print an error message (GitHub Actions annotation on CI) and exit 1.
die() {
	if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
		printf '::error::%s\n' "$*"
	elif [ -n "${LOG_PREFIX:-}" ]; then
		printf '[%s] ERROR: %s\n' "$LOG_PREFIX" "$*" >&2
	else
		printf 'ERROR: %s\n' "$*" >&2
	fi
	exit 1
}

# Ensure a required command exists in PATH.
require_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# Remove the shared temporary directory if it was created.
cleanup_tmp_dir() {
	if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
}

# Lazily create the shared per-run temporary directory.
init_tmp_dir() {
	[ -n "${TMP_DIR:-}" ] || TMP_DIR="$(mktemp -d)"
}

# Ensure temporary files are removed on script exit
trap cleanup_tmp_dir EXIT

# Execute curl with strict error handling and standard retry settings.
curl_fetch() {
	curl -fsSL "${CURL_RETRY_OPTS[@]}" "$@"
}

# Download a URL to out_file and print the HTTP status code (or 000 on network error).
curl_http_code() {
	local url="$1" out_file="$2"
	curl -sSL "${CURL_RETRY_OPTS[@]}" -w '%{http_code}' -o "$out_file" "$url" || printf '000'
}

# Map supported OpenWrt target/subtarget pairs to their shared package architecture.
target_to_arch() {
	case "$1" in
		mediatek/filogic|mediatek/mt7622) printf 'aarch64_cortex-a53\n' ;;
		*) return 1 ;;
	esac
}

# Map supported router CPU architectures to a representative OpenWrt SDK target/subtarget.
arch_to_target() {
	case "$1" in
		aarch64_cortex-a53) printf 'mediatek/filogic\n' ;;
		*) return 1 ;;
	esac
}

# Discover all OpenWrt package directories (packages/<category>/<package>) under repo_root.
discover_packages() {
	local repo_root="$1"
	[ -d "${repo_root}/packages" ] || return 0
	find "${repo_root}/packages" -mindepth 3 -maxdepth 3 -name Makefile \
		-exec grep -lE 'call (BuildPackage|KernelPackage)' {} + \
		| sed -e "s|^${repo_root}/||" -e 's|/Makefile$||' | sort
}

# Parse comma-separated pkg=ver entries into the caller's associative array.
parse_version_overrides() {
	local spec="$1"
	# shellcheck disable=SC2034
	local -n _overrides_out="$2"
	local entry pkg ver
	local -a entries=()

	# Split comma-separated pairs and store normalized (v-stripped) versions
	IFS=',' read -r -a entries <<< "$spec"
	for entry in "${entries[@]}"; do
		[ -n "$entry" ] || continue
		[[ "$entry" == *=* ]] || die "Invalid version override '${entry}' (expected pkg=version)"
		pkg="${entry%%=*}"
		ver="${entry#*=}"
		[ -n "$pkg" ] && [ -n "$ver" ] || die "Invalid version override '${entry}' (expected pkg=version)"
		_overrides_out["$pkg"]="${ver#v}"
	done
}

# Read PKG_VERSION from a package Makefile.
makefile_pkg_version() {
	sed -nE 's|^PKG_VERSION:=(.*)$|\1|p' "$1" | head -n 1
}

# Extract GitHub owner/repo from a package Makefile's PKG_SOURCE_URL or URL (empty if non-GitHub).
github_repo_from_makefile() {
	local mk="$1" repo=""
	repo="$(sed -nE \
		-e 's|^[[:space:]]*PKG_SOURCE_URL:=.*(codeload\.)?github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+).*|\2|p' \
		-e 's|^[[:space:]]*URL:=.*github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+).*|\1|p' \
		"$mk" | head -n 1 || true)"
	printf '%s\n' "${repo%.git}"
}

# Query the GitHub API for the latest release tag of an owner/repo,
# falling back to the public /releases/latest redirect when unauthenticated rate limits apply.
resolve_latest_github_version() {
	local repo="$1"
	local -a api_args=(-H "Accept: application/vnd.github+json")
	local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
	[ -n "$token" ] && api_args+=(-H "Authorization: Bearer ${token}")

	# Try the GitHub Releases API first
	local tag="" effective_url=""
	tag="$(curl_fetch "${api_args[@]}" "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
		| sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1 || true)"

	# Fall back to following the /releases/latest HTTP redirect
	if [ -z "$tag" ]; then
		effective_url="$(curl_fetch -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" || true)"
		if [[ "$effective_url" == *"/releases/tag/"* ]]; then
			tag="${effective_url##*/releases/tag/}"
			tag="${tag%%[?#]*}"
		fi
	fi

	# Validate and strip leading 'v' prefix from tag
	[ -n "$tag" ] || die "Failed to determine latest release tag from github.com/${repo}"
	printf '%s\n' "${tag#v}"
}

# Resolve target version: explicit override > PKG_VERSION:=latest (GitHub API) > pinned Makefile.
resolve_package_version() {
	local pkg="$1" mk="$2" override="${3:-}"
	local pinned_ver repo
	pinned_ver="$(makefile_pkg_version "$mk")"
	override="${override#v}"

	# Select explicit override, dynamic latest release, or pinned Makefile version
	if [ -n "$override" ] && [ "$override" != "latest" ]; then
		printf '%s\n' "$override"
	elif [ "$override" = "latest" ] || [ "$pinned_ver" = "latest" ]; then
		repo="$(github_repo_from_makefile "$mk")"
		[ -n "$repo" ] || die "Package '${pkg}' uses latest resolution but has no GitHub URL in ${mk}"
		resolve_latest_github_version "$repo"
	else
		printf '%s\n' "$pinned_ver"
	fi
}

# Generate a signed (when sign_key exists) or unsigned APK v3 packages.adb index.
apk_mkndx() {
	local apk_bin="$1" sign_key="$2" output="$3"
	shift 3

	# Build mkndx arguments and attach signing key when available
	local -a args=(mkndx --allow-untrusted)
	if [ -n "$sign_key" ] && [ -f "$sign_key" ]; then
		args+=(--sign-key "$sign_key")
	fi
	"$apk_bin" "${args[@]}" --output "$output" "$@"
}
