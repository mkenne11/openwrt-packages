#!/usr/bin/env bash
# Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) from this feed via Docker or native SDK.
# Automatically signs packages using keys/private-key.pem and keys/public-key.pem when present.
# Outputs architecture-indexed packages and SHA256SUMS to dist/<series>/<arch>/.
set -euo pipefail

# Default configuration (JOBS and VERBOSE may be overridden via environment variables)
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TARGET_SPEC="mediatek/filogic"
BUILD_MODE="docker"
OPENWRT_VERSION="${OPENWRT_VERSION:-}"
OPENWRT_SERIES=""
FEED_NAME="custom"
PACKAGES_SPEC="all"
CTRLD_VERSION=""
SIGN_KEY=""
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
EXPORT_APK_BIN=""
USE_CACHE=1
FORCE_IPV4=0
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
VERBOSE="${VERBOSE:-0}"

CLEANUP_TMP_DIR=""
CLEANUP_CONTAINER_ID=""

# Print CLI usage, options, and examples.
usage() {
	cat <<'EOF'
Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) into dist/<series>/<arch>/.
Signs automatically when keys/private-key.pem exists.

Usage:
  scripts/build-apk.sh [options]

Options:
  -t, --target <target/subtarget>  mediatek/filogic (default) or mediatek/mt7622
  -p, --package <name|all>         Comma-separated package(s) or 'all' (default: all)
  -m, --mode <docker|sdk>          Build backend: docker (default) or native sdk
  -o, --openwrt-version <ver>      OpenWrt release version (default: first OPENWRT_VERSIONS entry in ci.yml)
      --openwrt-series <series>    OpenWrt series label & Docker tag (default: derived from --openwrt-version)
  -v, --ctrld-version <ver>        ctrld PKG_VERSION: 'latest' (default), 'pinned', or explicit version
      --export-apk-bin <path>      Export the SDK's static host `apk` v3 binary to <path>
      --no-cache                   Disable Docker download volume / native SDK caching
      --ipv4                       Force IPv4 for curl downloads
  -h, --help                       Show this help message
EOF
}

# Print a prefixed informational message to stdout.
log() {
	printf '[build-apk] %s\n' "$*"
}

# Print a prefixed error message to stderr and exit with status 1.
die() {
	printf '[build-apk] ERROR: %s\n' "$*" >&2
	exit 1
}

# Verify a required command is available in PATH.
require_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# Remove temporary build directories and any leftover Docker container on exit.
cleanup_all() {
	if [ -n "${CLEANUP_CONTAINER_ID:-}" ]; then
		docker rm -f "$CLEANUP_CONTAINER_ID" >/dev/null 2>&1 || true
		CLEANUP_CONTAINER_ID=""
	fi
	if [ -n "${CLEANUP_TMP_DIR:-}" ] && [ -d "$CLEANUP_TMP_DIR" ]; then
		rm -rf "$CLEANUP_TMP_DIR"
		CLEANUP_TMP_DIR=""
	fi
}
trap cleanup_all EXIT

# Read the primary (first) OpenWrt build version from .github/workflows/ci.yml.
default_openwrt_version() {
	local ci_file="${REPO_ROOT}/.github/workflows/ci.yml" ver=""
	if [ -f "$ci_file" ]; then
		ver="$(grep -E '^[[:space:]]*OPENWRT_VERSIONS:' "$ci_file" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)"
	fi
	[ -n "$ver" ] || die "Could not determine OPENWRT_VERSIONS from .github/workflows/ci.yml (pass --openwrt-version)"
	printf '%s\n' "$ver"
}

# Parse and validate CLI flags, target/subtarget, build mode, and OpenWrt series.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			-t|--target)          TARGET_SPEC="${2:?missing value for $1}"; shift 2 ;;
			-p|--package)         PACKAGES_SPEC="${2:?missing value for $1}"; shift 2 ;;
			-m|--mode)            BUILD_MODE="${2:?missing value for $1}"; shift 2 ;;
			-o|--openwrt-version) OPENWRT_VERSION="${2:?missing value for $1}"; shift 2 ;;
			--openwrt-series)     OPENWRT_SERIES="${2:?missing value for $1}"; shift 2 ;;
			-v|--ctrld-version)   CTRLD_VERSION="${2:?missing value for $1}"; CTRLD_VERSION="${CTRLD_VERSION#v}"; shift 2 ;;
			--export-apk-bin)     EXPORT_APK_BIN="${2:?missing value for $1}"; shift 2 ;;
			--no-cache)           USE_CACHE=0; shift ;;
			--ipv4)               FORCE_IPV4=1; shift ;;
			-h|--help)            usage; exit 0 ;;
			*)                    die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	case "$TARGET_SPEC" in
		mediatek/filogic|mediatek/mt7622)
			TARGET="${TARGET_SPEC%%/*}"
			SUBTARGET="${TARGET_SPEC#*/}"
			;;
		*) die "Unsupported --target '${TARGET_SPEC}': only 'mediatek/filogic' and 'mediatek/mt7622' are supported" ;;
	esac

	case "$BUILD_MODE" in
		docker|sdk) ;;
		*) die "Unsupported --mode '${BUILD_MODE}': expected 'docker' or 'sdk'" ;;
	esac

	if [ -z "$OPENWRT_VERSION" ] && { [ -z "$OPENWRT_SERIES" ] || [ "$BUILD_MODE" = "sdk" ]; }; then
		OPENWRT_VERSION="$(default_openwrt_version)"
	fi
	if [ -z "$OPENWRT_SERIES" ]; then
		OPENWRT_SERIES="$(printf '%s\n' "$OPENWRT_VERSION" | awk -F. '{print $1 "." $2}')"
	fi
}

# Find all OpenWrt package directories (<category>/<package>) in the repository.
discover_feed_packages() {
	find "$REPO_ROOT" -mindepth 3 -maxdepth 3 -name Makefile \
		-not -path "${REPO_ROOT}/.*/*" -not -path "${REPO_ROOT}/dist/*" \
		-not -path "${REPO_ROOT}/public/*" -not -path "${REPO_ROOT}/scripts/*" \
		-not -path "${REPO_ROOT}/keys/*" \
		-exec grep -lE 'call (BuildPackage|KernelPackage)' {} + \
		| sed -e "s|^${REPO_ROOT}/||" -e 's|/Makefile$||' | sort
}

# Query the GitHub API for the latest Control-D-Inc/ctrld release version.
resolve_latest_ctrld_version() {
	require_cmd curl
	local -a curl_args=(-fsSL -H "Accept: application/vnd.github+json")
	[ "$FORCE_IPV4" -eq 1 ] && curl_args+=(-4)
	local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
	[ -n "$token" ] && curl_args+=(-H "Authorization: Bearer ${token}")

	local tag
	tag="$(curl "${curl_args[@]}" "https://api.github.com/repos/Control-D-Inc/ctrld/releases/latest" \
		| sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
	[ -n "$tag" ] || die "Failed to determine latest release tag from github.com/Control-D-Inc/ctrld"
	printf '%s\n' "${tag#v}"
}

# Resolve requested package names against discovered feed packages and determine ctrld version.
resolve_packages() {
	mapfile -t ALL_PKG_PATHS < <(discover_feed_packages)
	[ "${#ALL_PKG_PATHS[@]}" -gt 0 ] || die "No OpenWrt packages found under ${REPO_ROOT}/<category>/<package>/Makefile"

	local -A avail_pkgs=()
	local p req pkg
	for p in "${ALL_PKG_PATHS[@]}"; do
		avail_pkgs["$(basename "$p")"]=1
	done

	SELECTED_PKGS=()
	if [ "$PACKAGES_SPEC" = "all" ]; then
		for p in "${ALL_PKG_PATHS[@]}"; do
			SELECTED_PKGS+=("$(basename "$p")")
		done
	else
		local -a requested=()
		IFS=',' read -r -a requested <<< "$PACKAGES_SPEC"
		for req in "${requested[@]}"; do
			[ -n "${avail_pkgs[$req]:-}" ] || die "Requested package '${req}' not found in feed (available: ${ALL_PKG_PATHS[*]})"
			SELECTED_PKGS+=("$req")
		done
	fi

	SELECTED_PKGS_STR="${SELECTED_PKGS[*]}"
	log "Feed '${FEED_NAME}' packages to build: ${SELECTED_PKGS_STR}"

	for pkg in "${SELECTED_PKGS[@]}"; do
		if [ "$pkg" = "ctrld" ]; then
			if [ "$CTRLD_VERSION" = "pinned" ]; then
				CTRLD_VERSION=""
				log "Using pinned ctrld PKG_VERSION from net/ctrld/Makefile"
			elif [ -z "$CTRLD_VERSION" ] || [ "$CTRLD_VERSION" = "latest" ]; then
				log "Resolving latest Control-D-Inc/ctrld release tag..."
				CTRLD_VERSION="$(resolve_latest_ctrld_version)"
				log "Resolved latest ctrld release version: ${CTRLD_VERSION}"
			fi
			break
		fi
	done
}

# Stage a clean copy of feed packages on the host and apply version/release overrides.
stage_feed_dir() {
	local dest="$1" rel_path pkg pkg_mk current_ver ctrld_mk
	mkdir -p "$dest"
	for rel_path in "${ALL_PKG_PATHS[@]}"; do
		mkdir -p "${dest}/$(dirname "$rel_path")"
		cp -a "${REPO_ROOT}/${rel_path}" "${dest}/${rel_path}"
	done

	ctrld_mk="${dest}/net/ctrld/Makefile"
	if [ -n "$CTRLD_VERSION" ] && [ -f "$ctrld_mk" ]; then
		current_ver="$(sed -nE 's|^PKG_VERSION:=(.*)$|\1|p' "$ctrld_mk" | head -n 1)"
		log "Overriding staged ctrld PKG_VERSION=${CTRLD_VERSION}"
		sed -i -E "s|^PKG_VERSION:=.*|PKG_VERSION:=${CTRLD_VERSION}|" "$ctrld_mk"
		if [ "$CTRLD_VERSION" != "$current_ver" ]; then
			log "Setting staged ctrld PKG_HASH:=skip for unpinned version override"
			sed -i -E "s|^PKG_HASH:=.*|PKG_HASH:=skip|" "$ctrld_mk"
		fi
	fi

	for pkg in "${SELECTED_PKGS[@]}"; do
		pkg_mk="$(find "$dest" -mindepth 3 -maxdepth 3 -path "*/${pkg}/Makefile" | head -n 1 || true)"
		[ -n "$pkg_mk" ] && sed -i -E 's|^PKG_RELEASE:=.*|PKG_RELEASE:=1|' "$pkg_mk"
	done

	chmod -R a+rX "$dest"
}

# Generate the inner build runner executed inside either Docker SDK or native SDK.
generate_sdk_runner() {
	local runner_path="$1"
	cat <<'EOF' > "$runner_path"
#!/usr/bin/env bash
set -euo pipefail

# Runtime configuration supplied by the host wrapper
SDK_DIR="${SDK_DIR:-/builder}"
FEED_SRC="${FEED_SRC:-/tmp/openwrt-feed}"
FEED_NAME="${FEED_NAME:-custom}"
PACKAGES_LIST="${PACKAGES_LIST:-ctrld}"
EXPORT_DIR="${EXPORT_DIR:-/builder/export}"
SIGN_KEY_FILE="${SIGN_KEY_FILE:-}"
JOBS="${JOBS:-4}"
VERBOSE="${VERBOSE:-0}"

cd "$SDK_DIR"

# OpenWrt 25.12 Docker SDK containers start lean and fetch the SDK via setup.sh
if [ ! -d "./scripts" ] && [ -x "./setup.sh" ]; then
	for attempt in 1 2 3 4 5; do
		echo "[sdk] Running ./setup.sh (attempt ${attempt}/5)..."
		if ./setup.sh; then break; fi
		rc=$?
		[ "$attempt" -lt 5 ] || { echo "[sdk] ERROR: ./setup.sh failed after 5 attempts (exit ${rc})" >&2; exit "$rc"; }
		delay=$((attempt * 10))
		echo "[sdk] WARNING: ./setup.sh failed (exit ${rc}); retrying in ${delay}s..." >&2
		rm -f ./openwrt-sdk-*.tar.* ./sha256sums ./sha256sums.asc
		sleep "$delay"
	done
fi

[ -x "./scripts/feeds" ] || { echo "[sdk] ERROR: ./scripts/feeds not found in $SDK_DIR" >&2; exit 1; }
read -r -a PKGS <<< "$PACKAGES_LIST"

# Register staged feed via src-cpy for clean origin metadata (feeds/<name>/<pkg>)
echo "[sdk] Registering feed '${FEED_NAME}' via src-cpy (${FEED_SRC})..."
grep -vE "^src-(link|cpy)[[:space:]]+${FEED_NAME}[[:space:]]" feeds.conf.default > feeds.conf || true
printf 'src-cpy %s %s\n' "$FEED_NAME" "$FEED_SRC" >> feeds.conf
rm -rf "${SDK_DIR}/tmp/.packageinfo" "${SDK_DIR}/tmp/info"

# Update feeds and install build dependencies + target packages
echo "[sdk] Updating OpenWrt feeds and installing packages..."
if grep -qE '^[[:space:]]*src-[^[:space:]]+[[:space:]]+base[[:space:]]' feeds.conf.default 2>/dev/null; then
	./scripts/feeds update base packages "$FEED_NAME"
	./scripts/feeds install -p base ca-certificates
else
	./scripts/feeds update packages "$FEED_NAME"
fi
mapfile -t GO_PKGS < <(sed -nE 's/^PKG_BUILD_DEPENDS:=//p' "${FEED_SRC}"/*/*/Makefile 2>/dev/null | grep -oE 'golang[0-9.]*' | sort -u)
./scripts/feeds install -p packages "${GO_PKGS[@]:-golang}"
for pkg in "${PKGS[@]}"; do
	./scripts/feeds install -f -p "$FEED_NAME" "$pkg"
done

# Configure APK v3 build and compile selected packages
{
	printf 'CONFIG_USE_APK=y\nCONFIG_ALL=n\nCONFIG_ALL_KMODS=n\nCONFIG_ALL_NONSHARED=n\nCONFIG_DEVEL=y\nCONFIG_SIGNED_PACKAGES=n\n'
	for pkg in "${PKGS[@]}"; do
		printf 'CONFIG_PACKAGE_%s=m\n' "$pkg"
	done
} > .config

make defconfig
grep -q '^CONFIG_USE_APK=y' .config || { echo "[sdk] ERROR: CONFIG_USE_APK=y is not active (requires OpenWrt 25.12+ SDK)." >&2; exit 1; }

make_opts=()
[ "$VERBOSE" -eq 1 ] && make_opts+=(V=s)
rm -rf "${SDK_DIR}"/bin/packages/*/"${FEED_NAME}"

for pkg in "${PKGS[@]}"; do
	echo "[sdk] Downloading ${pkg} sources..."
	pkg_mk="$(find "$FEED_SRC" -mindepth 3 -maxdepth 3 -path "*/${pkg}/Makefile" | head -n 1 || true)"
	if [ -n "$pkg_mk" ] && grep -qE '^PKG_(MIRROR_)?HASH:=skip$' "$pkg_mk"; then
		rm -f "${SDK_DIR}/dl/${pkg}"-*.tar.*
	fi
	make "package/feeds/${FEED_NAME}/${pkg}/download" "${make_opts[@]}"

	echo "[sdk] Compiling ${pkg} APK package (jobs=${JOBS})..."
	make "package/feeds/${FEED_NAME}/${pkg}/compile" -j"${JOBS}" "${make_opts[@]}"
done

# Collect built .apk files, sign/index packages.adb, and compute SHA256SUMS
rm -rf "$EXPORT_DIR"
mkdir -p "$EXPORT_DIR"

mapfile -t APK_FILES < <(find "${SDK_DIR}/bin/packages" -path "*/${FEED_NAME}/*.apk" -type f | sort)
[ "${#APK_FILES[@]}" -gt 0 ] || { echo "[sdk] ERROR: No .apk packages found under ${SDK_DIR}/bin/packages/*/${FEED_NAME}" >&2; exit 1; }

PKG_ARCH="$(basename "$(dirname "$(dirname "${APK_FILES[0]}")")")"
printf '%s\n' "$PKG_ARCH" > "${EXPORT_DIR}/.arch"
cp -f "${APK_FILES[@]}" "${EXPORT_DIR}/"

APK_BIN="${SDK_DIR}/staging_dir/host/bin/apk"
[ -x "$APK_BIN" ] || APK_BIN="$(command -v apk || true)"
[ -x "$APK_BIN" ] || { echo "[sdk] ERROR: host apk binary not found in SDK" >&2; exit 1; }

cd "$EXPORT_DIR"
if [ -n "$SIGN_KEY_FILE" ] && [ -f "$SIGN_KEY_FILE" ]; then
	echo "[sdk] Signing .apk package(s) and generating signed packages.adb..."
	for f in *.apk; do
		"$APK_BIN" adbsign --allow-untrusted --sign-key "$SIGN_KEY_FILE" "$f"
	done
	"$APK_BIN" mkndx --allow-untrusted --sign-key "$SIGN_KEY_FILE" --output packages.adb ./*.apk
else
	echo "[sdk] Generating unsigned packages.adb..."
	"$APK_BIN" mkndx --allow-untrusted --output packages.adb ./*.apk
fi

sha256sum ./*.apk packages.adb > SHA256SUMS

apk_host="$(dirname "$APK_BIN")/.apk.bin"
[ -x "$apk_host" ] || apk_host="$APK_BIN"
cp -f "$apk_host" "${EXPORT_DIR}/.apk-host"

echo "[sdk] Build artifacts ready (arch=${PKG_ARCH}):"
ls -lh "$EXPORT_DIR"
EOF
	chmod 755 "$runner_path"
}

# Run the SDK build runner inside an official OpenWrt Docker SDK container.
build_with_docker() {
	require_cmd docker

	local docker_image="ghcr.io/openwrt/sdk:${TARGET}-${SUBTARGET}-openwrt-${OPENWRT_SERIES}"
	log "Building feed packages in Docker using ${docker_image}"

	CLEANUP_CONTAINER_ID="openwrt-apk-build-$$-$(date +%s)"
	local cid="$CLEANUP_CONTAINER_ID"

	local -a docker_args=(
		--name "$cid"
		-e "SDK_DIR=/builder"
		-e "FEED_SRC=/tmp/openwrt-feed"
		-e "FEED_NAME=${FEED_NAME}"
		-e "PACKAGES_LIST=${SELECTED_PKGS_STR}"
		-e "EXPORT_DIR=/builder/export"
		-e "JOBS=${JOBS}"
		-e "VERBOSE=${VERBOSE}"
	)
	[ "$USE_CACHE" -eq 1 ] && docker_args+=(-v "openwrt-${OPENWRT_SERIES}-apk-dl-cache:/builder/dl")
	[ -n "$SIGN_KEY" ] && docker_args+=(-e "SIGN_KEY_FILE=/tmp/private-key.pem")

	docker pull "$docker_image"
	docker create "${docker_args[@]}" "$docker_image" bash /tmp/run-build.sh >/dev/null
	docker cp "${TMP_DIR}/openwrt-feed" "${cid}:/tmp/openwrt-feed"
	docker cp "${TMP_DIR}/run-build.sh" "${cid}:/tmp/run-build.sh"

	if [ -n "$SIGN_KEY" ]; then
		cp "$SIGN_KEY" "${TMP_DIR}/private-key.pem"
		chmod 644 "${TMP_DIR}/private-key.pem"
		docker cp "${TMP_DIR}/private-key.pem" "${cid}:/tmp/private-key.pem"
		rm -f "${TMP_DIR}/private-key.pem"
	fi

	docker start -a "$cid"
	docker cp "${cid}:/builder/export/." "${STAGED_EXPORT_DIR}/"
}

# Download, verify, extract, and run the native OpenWrt SDK tarball locally.
build_with_native_sdk() {
	local cmd
	for cmd in curl tar sha256sum make zstd; do
		require_cmd "$cmd"
	done

	local base_url="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"
	local cache_root="${REPO_ROOT}/.build/sdk/${OPENWRT_VERSION}/${TARGET}-${SUBTARGET}"
	mkdir -p "$cache_root"

	log "Fetching OpenWrt ${OPENWRT_VERSION} SDK metadata from ${base_url}/sha256sums"
	local sums_file="${cache_root}/sha256sums"
	curl -fsSL "${base_url}/sha256sums" -o "$sums_file" \
		|| die "Failed to fetch ${base_url}/sha256sums (verify --openwrt-version and --target)"

	local sdk_sha="" sdk_archive=""
	read -r sdk_sha sdk_archive < <(
		awk -v prefix="openwrt-sdk-${OPENWRT_VERSION}-" '
			index($2, prefix) > 0 && $2 ~ /\.tar\.(zst|xz)$/ {
				sub(/^\*/, "", $2); print $1, $2; exit
			}
		' "$sums_file"
	) || true
	[ -n "$sdk_archive" ] || die "Could not locate openwrt-sdk-${OPENWRT_VERSION} tarball in sha256sums"

	local archive_path="${cache_root}/${sdk_archive}"
	if [ "$USE_CACHE" -eq 0 ] || [ ! -f "$archive_path" ]; then
		log "Downloading ${sdk_archive}..."
		curl -fL --progress-bar "${base_url}/${sdk_archive}" -o "$archive_path"
	else
		log "Using cached SDK archive: ${archive_path}"
	fi

	log "Verifying SHA-256 checksum for ${sdk_archive}..."
	printf '%s  %s\n' "$sdk_sha" "$archive_path" | sha256sum -c -

	local sdk_dir="${cache_root}/sdk"
	if [ "$USE_CACHE" -eq 0 ] || [ ! -d "${sdk_dir}/scripts" ]; then
		log "Extracting SDK into ${sdk_dir}..."
		rm -rf "$sdk_dir"
		mkdir -p "$sdk_dir"
		case "$sdk_archive" in
			*.tar.zst) zstd -dc "$archive_path" | tar -xf - --strip-components=1 -C "$sdk_dir" ;;
			*.tar.xz)  tar -xJf "$archive_path" --strip-components=1 -C "$sdk_dir" ;;
			*)         die "Unsupported SDK archive extension: $sdk_archive" ;;
		esac
	fi

	SDK_DIR="$sdk_dir" \
	FEED_SRC="${TMP_DIR}/openwrt-feed" \
	FEED_NAME="$FEED_NAME" \
	PACKAGES_LIST="$SELECTED_PKGS_STR" \
	EXPORT_DIR="$STAGED_EXPORT_DIR" \
	SIGN_KEY_FILE="$SIGN_KEY" \
	JOBS="$JOBS" \
	VERBOSE="$VERBOSE" \
	bash "${TMP_DIR}/run-build.sh"
}

# Export built .apk files, packages.adb, SHA256SUMS, public key, and optional host apk binary to dist/.
export_artifacts() {
	local detected_arch=""
	if [ -f "${STAGED_EXPORT_DIR}/.arch" ]; then
		detected_arch="$(cat "${STAGED_EXPORT_DIR}/.arch")"
		rm -f "${STAGED_EXPORT_DIR}/.arch"
	fi

	if [ -f "${STAGED_EXPORT_DIR}/.apk-host" ]; then
		if [ -n "$EXPORT_APK_BIN" ]; then
			mkdir -p "$(dirname -- "$EXPORT_APK_BIN")"
			cp -f "${STAGED_EXPORT_DIR}/.apk-host" "$EXPORT_APK_BIN"
			chmod 755 "$EXPORT_APK_BIN"
			log "Exported host apk binary to: ${EXPORT_APK_BIN}"
		fi
		rm -f "${STAGED_EXPORT_DIR}/.apk-host"
	elif [ -n "$EXPORT_APK_BIN" ]; then
		die "Requested --export-apk-bin '${EXPORT_APK_BIN}', but host apk binary was not found in SDK"
	fi

	local out_dir="${REPO_ROOT}/dist/${OPENWRT_SERIES}/${detected_arch:-${TARGET}-${SUBTARGET}}"
	mkdir -p "$out_dir"
	rm -f "${out_dir}"/*.apk "${out_dir}/packages.adb" "${out_dir}/SHA256SUMS" "${out_dir}/public-key.pem"
	cp -a "${STAGED_EXPORT_DIR}/." "${out_dir}/"

	if [ -n "$SIGN_KEY" ] && [ -f "$PUB_KEY" ]; then
		cp -f "$PUB_KEY" "${out_dir}/public-key.pem"
	fi

	local -a built_apks=("${out_dir}"/*.apk)
	[ -f "${built_apks[0]}" ] || die "Expected .apk package(s) not found in ${out_dir}"

	log "Success! Package(s) generated in: ${out_dir} (arch=${detected_arch:-unknown})"
	local apk_f
	for apk_f in "${built_apks[@]}"; do
		log "  - ${apk_f}"
	done

	if [ -z "${GITHUB_ACTIONS:-}" ]; then
		local built_ctrld
		built_ctrld="$(find "$out_dir" -maxdepth 1 -type f -name 'ctrld-*.apk' | sort | tail -n 1 || true)"
		if [ -n "$built_ctrld" ]; then
			printf '\nNext step - install ctrld on your router:\n'
			printf '  ./net/ctrld/scripts/install-openwrt.sh --host root@192.168.1.1 --apk "%s" --cd YOUR_RESOLVER_ID\n' "$built_ctrld"
		fi
	fi
}

# Entrypoint orchestrating argument parsing, staging, SDK build execution, and artifact export.
main() {
	parse_args "$@"
	resolve_packages

	if [ -f "${REPO_ROOT}/keys/private-key.pem" ]; then
		SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
		log "Using signing key: ${SIGN_KEY}"
	fi

	CLEANUP_TMP_DIR="$(mktemp -d)"
	TMP_DIR="$CLEANUP_TMP_DIR"
	STAGED_EXPORT_DIR="${TMP_DIR}/export"
	mkdir -p "$STAGED_EXPORT_DIR"

	if [ "$FORCE_IPV4" -eq 1 ]; then
		mkdir -p "${TMP_DIR}/curl-home"
		printf 'ipv4\n' > "${TMP_DIR}/curl-home/.curlrc"
		export CURL_HOME="${TMP_DIR}/curl-home"
		log "Forcing IPv4 for curl downloads"
	fi

	generate_sdk_runner "${TMP_DIR}/run-build.sh"
	stage_feed_dir "${TMP_DIR}/openwrt-feed"

	if [ "$BUILD_MODE" = "docker" ]; then
		build_with_docker
	else
		build_with_native_sdk
	fi

	export_artifacts
}

main "$@"
