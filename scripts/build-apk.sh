#!/usr/bin/env bash
# Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) using the native OpenWrt SDK.
# Automatically signs packages with keys/private-key.pem when present and writes outputs to dist/<series>/<arch>/.
set -euo pipefail

# Repository paths and default build configuration (JOBS/VERBOSE may be overridden via env)
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TARGET_SPEC="mediatek/filogic"
OPENWRT_VERSION="${OPENWRT_VERSION:-}"
OPENWRT_SERIES=""
FEED_NAME="custom"
PACKAGES_SPEC="all"
VERSION_MODE="latest"
declare -A VERSION_OVERRIDES=()
declare -A RESOLVED_VERSIONS=()
declare -A PKG_PATH_BY_NAME=()
SIGN_KEY=""
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
EXPORT_APK_BIN=""
USE_CACHE=1
FORCE_IPV4=0
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
VERBOSE="${VERBOSE:-0}"
TMP_DIR=""

# Print CLI usage and available options.
usage() {
	cat <<'EOF'
Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) into dist/<series>/<arch>/
using the native OpenWrt SDK. Signs automatically when keys/private-key.pem exists.

Usage:
  scripts/build-apk.sh [options]

Options:
  -t, --target <target/subtarget>  mediatek/filogic (default) or mediatek/mt7622
  -p, --package <name|all>         Comma-separated package(s) or 'all' (default: all)
  -o, --openwrt-version <ver>      OpenWrt release version (default: first OPENWRT_VERSIONS in build-publish-packages.yml)
      --version-mode <mode>        Default version mode: 'latest' (default) or 'pinned'
  -v, --version <pkg=ver,...>      Per-package version override (repeatable; value may be 'latest', 'pinned', or explicit version)
      --export-apk-bin <path>      Export the SDK's static host `apk` v3 binary to <path>
      --no-cache                   Re-download and re-extract the native OpenWrt SDK
      --ipv4                       Force IPv4 for curl downloads
  -h, --help                       Show this help message
EOF
}

# Logging, error exit, and prerequisite command helpers.
log() { printf '[build-apk] %s\n' "$*"; }
die() { printf '[build-apk] ERROR: %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"; }

# Remove temporary staging and curl config directories on exit.
cleanup() {
	if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
}
trap cleanup EXIT

# Read the primary OpenWrt release version from .github/workflows/build-publish-packages.yml.
default_openwrt_version() {
	local wf_file="${REPO_ROOT}/.github/workflows/build-publish-packages.yml" ver=""
	if [ -f "$wf_file" ]; then
		ver="$(grep -E '^[[:space:]]*OPENWRT_VERSIONS:' "$wf_file" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)"
	fi
	[ -n "$ver" ] || die "Could not determine OPENWRT_VERSIONS from .github/workflows/build-publish-packages.yml (pass --openwrt-version)"
	printf '%s\n' "$ver"
}

# Parse comma-separated pkg=ver overrides into VERSION_OVERRIDES.
parse_version_overrides() {
	local spec="$1" entry pkg ver
	local -a entries=()
	IFS=',' read -r -a entries <<< "$spec"
	for entry in "${entries[@]}"; do
		[ -n "$entry" ] || continue
		[[ "$entry" == *=* ]] || die "Invalid --version entry '${entry}' (expected pkg=version)"
		pkg="${entry%%=*}"
		ver="${entry#*=}"
		[ -n "$pkg" ] && [ -n "$ver" ] || die "Invalid --version entry '${entry}' (expected pkg=version)"
		VERSION_OVERRIDES["$pkg"]="${ver#v}"
	done
}

# Parse and validate CLI flags, target/subtarget, OpenWrt version/series, and export paths.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			-t|--target)          TARGET_SPEC="${2:?missing value for $1}"; shift 2 ;;
			-p|--package)         PACKAGES_SPEC="${2:?missing value for $1}"; shift 2 ;;
			-o|--openwrt-version) OPENWRT_VERSION="${2:?missing value for $1}"; shift 2 ;;
			--version-mode)       VERSION_MODE="${2:?missing value for $1}"; shift 2 ;;
			-v|--version)         parse_version_overrides "${2:?missing value for $1}"; shift 2 ;;
			--export-apk-bin)     EXPORT_APK_BIN="${2:?missing value for $1}"; shift 2 ;;
			--no-cache)           USE_CACHE=0; shift ;;
			--ipv4)               FORCE_IPV4=1; shift ;;
			-h|--help)            usage; exit 0 ;;
			*)                    die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	# Validate target/subtarget and split into TARGET and SUBTARGET
	case "$TARGET_SPEC" in
		mediatek/filogic|mediatek/mt7622)
			TARGET="${TARGET_SPEC%%/*}"
			SUBTARGET="${TARGET_SPEC#*/}"
			;;
		*) die "Unsupported --target '${TARGET_SPEC}': only 'mediatek/filogic' and 'mediatek/mt7622' are supported" ;;
	esac

	# Validate version mode
	case "$VERSION_MODE" in
		latest|pinned) ;;
		*) die "Unsupported --version-mode '${VERSION_MODE}': expected 'latest' or 'pinned'" ;;
	esac

	# Resolve default OpenWrt version, derive major.minor series, and normalize export path
	[ -n "$OPENWRT_VERSION" ] || OPENWRT_VERSION="$(default_openwrt_version)"
	[[ "$OPENWRT_VERSION" =~ ^([0-9]+\.[0-9]+)(\.[0-9]+)?$ ]] \
		|| die "Invalid --openwrt-version '${OPENWRT_VERSION}' (expected e.g. 25.12.6)"
	OPENWRT_SERIES="${BASH_REMATCH[1]}"

	if [ -n "$EXPORT_APK_BIN" ] && [[ "$EXPORT_APK_BIN" != /* ]]; then
		EXPORT_APK_BIN="${PWD}/${EXPORT_APK_BIN}"
	fi
}

# Extract GitHub owner/repo from a package Makefile's PKG_SOURCE_URL or URL (empty if non-GitHub).
github_repo_from_makefile() {
	local mk="$1" repo=""
	repo="$(sed -nE \
		-e 's|^[[:space:]]*PKG_SOURCE_URL:=.*(codeload\.)?github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+).*|\2|p' \
		-e 's|^[[:space:]]*URL:=.*github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+).*|\1|p' \
		"$mk" | head -n 1 || true)"
	repo="${repo%.git}"
	printf '%s\n' "$repo"
}

# Query the GitHub API for the latest release version tag of an owner/repo,
# falling back to the public /releases/latest redirect when unauthenticated API rate limits apply.
resolve_latest_github_version() {
	local repo="$1"
	local -a curl_args=(-fsSL --retry 3 --retry-delay 5)
	[ "$FORCE_IPV4" -eq 1 ] && curl_args+=(-4)
	local -a api_args=("${curl_args[@]}" -H "Accept: application/vnd.github+json")
	local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
	[ -n "$token" ] && api_args+=(-H "Authorization: Bearer ${token}")

	local tag="" effective_url=""
	tag="$(curl "${api_args[@]}" "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
		| sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1 || true)"

	if [ -z "$tag" ]; then
		effective_url="$(curl "${curl_args[@]}" -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" || true)"
		if [[ "$effective_url" == *"/releases/tag/"* ]]; then
			tag="${effective_url##*/releases/tag/}"
			tag="${tag%%[?#]*}"
		fi
	fi

	[ -n "$tag" ] || die "Failed to determine latest release tag from github.com/${repo}"
	printf '%s\n' "${tag#v}"
}

# Discover feed packages, validate requested names, and resolve target version per selected package.
resolve_packages() {
	mapfile -t ALL_PKG_PATHS < <(
		find "$REPO_ROOT" -mindepth 3 -maxdepth 3 -name Makefile \
			-not -path "${REPO_ROOT}/.*/*" -not -path "${REPO_ROOT}/dist/*" \
			-not -path "${REPO_ROOT}/public/*" -not -path "${REPO_ROOT}/scripts/*" \
			-not -path "${REPO_ROOT}/keys/*" \
			-exec grep -lE 'call (BuildPackage|KernelPackage)' {} + \
			| sed -e "s|^${REPO_ROOT}/||" -e 's|/Makefile$||' | sort
	)
	[ "${#ALL_PKG_PATHS[@]}" -gt 0 ] || die "No OpenWrt packages found under ${REPO_ROOT}/<category>/<package>/Makefile"

	# Index discovered package basenames to their relative feed paths
	local p req pkg mk pinned_ver override repo resolved
	for p in "${ALL_PKG_PATHS[@]}"; do
		PKG_PATH_BY_NAME["$(basename "$p")"]="$p"
	done

	# Expand 'all' or validate comma-separated requested package names
	SELECTED_PKGS=()
	if [ "$PACKAGES_SPEC" = "all" ]; then
		for p in "${ALL_PKG_PATHS[@]}"; do
			SELECTED_PKGS+=("$(basename "$p")")
		done
	else
		local -a requested=()
		IFS=',' read -r -a requested <<< "$PACKAGES_SPEC"
		for req in "${requested[@]}"; do
			[ -n "$req" ] || continue
			[ -n "${PKG_PATH_BY_NAME[$req]:-}" ] || die "Package '${req}' not found in feed (available: ${ALL_PKG_PATHS[*]})"
			SELECTED_PKGS+=("$req")
		done
	fi
	[ "${#SELECTED_PKGS[@]}" -gt 0 ] || die "No packages selected to build"

	log "Feed '${FEED_NAME}' packages to build: ${SELECTED_PKGS[*]}"

	# Resolve target version for each selected package (override -> latest/unpinned -> pinned Makefile)
	for pkg in "${SELECTED_PKGS[@]}"; do
		mk="${REPO_ROOT}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		pinned_ver="$(sed -nE 's|^PKG_VERSION:=(.*)$|\1|p' "$mk" | head -n 1)"
		override="${VERSION_OVERRIDES[$pkg]:-}"
		if [ -n "$override" ] && [ "$override" != "latest" ] && [ "$override" != "pinned" ]; then
			RESOLVED_VERSIONS["$pkg"]="$override"
			log "Package '${pkg}': using explicit version override ${override}"
		elif [ "$override" = "latest" ] || [ "$pinned_ver" = "latest" ] || { [ -z "$override" ] && [ "$VERSION_MODE" = "latest" ]; }; then
			repo="$(github_repo_from_makefile "$mk")"
			if [ -n "$repo" ]; then
				log "Package '${pkg}': resolving latest release tag from github.com/${repo}..."
				resolved="$(resolve_latest_github_version "$repo")"
				RESOLVED_VERSIONS["$pkg"]="$resolved"
				log "Package '${pkg}': resolved latest version ${resolved}"
			elif [ "$pinned_ver" = "latest" ]; then
				die "Package '${pkg}' uses PKG_VERSION:=latest but has no GitHub release URL in ${PKG_PATH_BY_NAME[$pkg]}/Makefile"
			else
				log "Package '${pkg}': no GitHub release URL found; using pinned PKG_VERSION"
			fi
		else
			log "Package '${pkg}': using pinned PKG_VERSION from ${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		fi
	done
}

# Stage a clean copy of feed packages in a temp dir, applying version overrides and PKG_RELEASE:=1.
stage_feed() {
	local dest="$1" rel_path pkg pkg_mk current_ver target_ver
	mkdir -p "$dest"
	for rel_path in "${ALL_PKG_PATHS[@]}"; do
		mkdir -p "${dest}/$(dirname "$rel_path")"
		cp -a "${REPO_ROOT}/${rel_path}" "${dest}/${rel_path}"
	done

	# Enforce PKG_RELEASE:=1 and apply any version overrides for selected packages
	for pkg in "${SELECTED_PKGS[@]}"; do
		pkg_mk="${dest}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		[ -f "$pkg_mk" ] || continue
		sed -i -E 's|^PKG_RELEASE:=.*|PKG_RELEASE:=1|' "$pkg_mk"

		target_ver="${RESOLVED_VERSIONS[$pkg]:-}"
		if [ -n "$target_ver" ]; then
			current_ver="$(sed -nE 's|^PKG_VERSION:=(.*)$|\1|p' "$pkg_mk" | head -n 1)"
			log "Overriding staged ${pkg} PKG_VERSION=${target_ver}"
			sed -i -E "s|^PKG_VERSION:=.*|PKG_VERSION:=${target_ver}|" "$pkg_mk"
			if [ "$target_ver" != "$current_ver" ]; then
				log "Setting staged ${pkg} PKG_HASH:=skip for unpinned version override"
				sed -i -E \
					-e 's|^PKG_HASH:=.*|PKG_HASH:=skip|' \
					-e 's|^PKG_MIRROR_HASH:=.*|PKG_MIRROR_HASH:=skip|' \
					"$pkg_mk"
			fi
		fi
	done
}

# Download, verify SHA-256, and extract (or reuse cached) native OpenWrt SDK tarball.
prepare_sdk() {
	local cmd
	for cmd in curl tar sha256sum make zstd; do
		require_cmd "$cmd"
	done

	# Fetch target sha256sums metadata from downloads.openwrt.org
	local base_url="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"
	local cache_root="${REPO_ROOT}/.build/sdk/${OPENWRT_VERSION}/${TARGET}-${SUBTARGET}"
	local sums_file="${cache_root}/sha256sums"
	mkdir -p "$cache_root"

	log "Fetching OpenWrt ${OPENWRT_VERSION} SDK metadata (${TARGET}/${SUBTARGET})..."
	curl -fsSL --retry 3 --retry-delay 5 "${base_url}/sha256sums" -o "$sums_file" \
		|| die "Failed to fetch ${base_url}/sha256sums (verify --openwrt-version and --target)"

	# Parse SDK tarball filename and expected SHA-256 hash from sha256sums
	local sdk_sha="" sdk_archive=""
	read -r sdk_sha sdk_archive < <(
		awk -v prefix="openwrt-sdk-${OPENWRT_VERSION}-" '
			index($2, prefix) > 0 && $2 ~ /\.tar\.(zst|xz)$/ { sub(/^\*/, "", $2); print $1, $2; exit }
		' "$sums_file"
	) || true
	[ -n "$sdk_archive" ] || die "Could not locate openwrt-sdk-${OPENWRT_VERSION} tarball in sha256sums"

	# Download (or reuse cached) SDK tarball, verify SHA-256, and extract into SDK_DIR
	local archive_path="${cache_root}/${sdk_archive}"
	if [ "$USE_CACHE" -eq 0 ] || [ ! -f "$archive_path" ]; then
		log "Downloading ${sdk_archive}..."
		curl -fL --retry 3 --retry-delay 5 --progress-bar "${base_url}/${sdk_archive}" -o "$archive_path"
	else
		log "Using cached SDK archive: ${archive_path}"
	fi

	log "Verifying SHA-256 checksum for ${sdk_archive}..."
	printf '%s  %s\n' "$sdk_sha" "$archive_path" | sha256sum -c -

	# Extract SDK tarball into SDK_DIR when uncached or missing
	SDK_DIR="${cache_root}/sdk"
	if [ "$USE_CACHE" -eq 0 ] || [ ! -d "${SDK_DIR}/scripts" ]; then
		log "Extracting SDK into ${SDK_DIR}..."
		rm -rf "$SDK_DIR"
		mkdir -p "$SDK_DIR"
		case "$sdk_archive" in
			*.tar.zst) zstd -dc "$archive_path" | tar -xf - --strip-components=1 -C "$SDK_DIR" ;;
			*.tar.xz)  tar -xJf "$archive_path" --strip-components=1 -C "$SDK_DIR" ;;
			*)         die "Unsupported SDK archive extension: $sdk_archive" ;;
		esac
	fi
}

# Register feed, compile selected packages in the native SDK, sign/index APK v3 artifacts, and export to dist/.
compile_and_export() {
	local feed_src="$1" pkg pkg_mk apk_bin apk_host pkg_arch out_dir f
	local -a go_pkgs=() make_opts=() apk_files=()
	[ "$VERBOSE" -eq 1 ] && make_opts+=(V=s)

	cd "$SDK_DIR"
	[ -x "./scripts/feeds" ] || die "./scripts/feeds not found in ${SDK_DIR}"

	# Register staged feed via src-cpy and track openwrt-<series> branch for the packages feed
	log "Registering feed '${FEED_NAME}' via src-cpy (packages feed -> openwrt-${OPENWRT_SERIES})..."
	sed -E \
		-e "/^src-(link|cpy)[[:space:]]+${FEED_NAME}[[:space:]]/d" \
		-e "s|^(src-git[[:space:]]+packages[[:space:]]+[^[:space:]^;]+)\^[0-9a-fA-F]+|\1;openwrt-${OPENWRT_SERIES}|" \
		feeds.conf.default > feeds.conf
	printf 'src-cpy %s %s\n' "$FEED_NAME" "$feed_src" >> feeds.conf
	rm -rf "${SDK_DIR}/tmp/.packageinfo" "${SDK_DIR}/tmp/info"

	# Update OpenWrt feeds and install base, Go toolchain, and selected feed packages
	log "Updating OpenWrt feeds and installing dependencies..."
	if grep -qE '^[[:space:]]*src-[^[:space:]]+([[:space:]]+--[^[:space:]]+)*[[:space:]]+base[[:space:]]' feeds.conf 2>/dev/null; then
		./scripts/feeds update base packages "$FEED_NAME"
		./scripts/feeds install -p base ca-certificates
	else
		./scripts/feeds update packages "$FEED_NAME"
	fi

	# Install required Go toolchain version(s) from packages feed and selected custom packages
	mapfile -t go_pkgs < <(sed -nE 's/^PKG_BUILD_DEPENDS:=//p' "${feed_src}"/*/*/Makefile 2>/dev/null | grep -oE 'golang[0-9.]*' | sort -u)
	if [ "${#go_pkgs[@]}" -gt 0 ]; then
		./scripts/feeds install -p packages "${go_pkgs[@]}"
	fi
	for pkg in "${SELECTED_PKGS[@]}"; do
		./scripts/feeds install -f -p "$FEED_NAME" "$pkg"
	done

	# Write minimal APK v3 .config for selected packages and expand defaults
	{
		printf 'CONFIG_USE_APK=y\nCONFIG_ALL=n\nCONFIG_ALL_KMODS=n\nCONFIG_ALL_NONSHARED=n\nCONFIG_DEVEL=y\nCONFIG_SIGNED_PACKAGES=n\n'
		for pkg in "${SELECTED_PKGS[@]}"; do
			printf 'CONFIG_PACKAGE_%s=m\n' "$pkg"
		done
	} > .config

	make defconfig
	grep -q '^CONFIG_USE_APK=y' .config || die "CONFIG_USE_APK=y is not active (requires OpenWrt 25.12+ SDK)"

	# Download sources and compile each selected package (re-running with -j1 V=s on failure)
	rm -rf "${SDK_DIR}"/bin/packages/*/"${FEED_NAME}"
	for pkg in "${SELECTED_PKGS[@]}"; do
		pkg_mk="${feed_src}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		if [ -f "$pkg_mk" ] && grep -qE '^PKG_(MIRROR_)?HASH:=skip$' "$pkg_mk"; then
			rm -f "${SDK_DIR}/dl/${pkg}"-*.tar.*
		fi
		log "Downloading ${pkg} sources..."
		make "package/feeds/${FEED_NAME}/${pkg}/download" "${make_opts[@]}"
		log "Compiling ${pkg} APK package (jobs=${JOBS})..."
		if ! make "package/feeds/${FEED_NAME}/${pkg}/compile" -j"${JOBS}" "${make_opts[@]}"; then
			if [ "$VERBOSE" -eq 0 ]; then
				log "Compile failed; re-running ${pkg} with -j1 V=s for error details..."
				make "package/feeds/${FEED_NAME}/${pkg}/compile" -j1 V=s
			fi
			exit 1
		fi
	done

	# Locate built .apk files and the SDK host apk v3 binary (optionally exporting static .apk.bin)
	mapfile -t apk_files < <(find "${SDK_DIR}/bin/packages" -path "*/${FEED_NAME}/*.apk" -type f | sort)
	[ "${#apk_files[@]}" -gt 0 ] || die "No .apk packages found under ${SDK_DIR}/bin/packages/*/${FEED_NAME}"

	# Derive package architecture from output path and locate host apk binary
	pkg_arch="$(basename "$(dirname "$(dirname "${apk_files[0]}")")")"
	apk_bin="${SDK_DIR}/staging_dir/host/bin/apk"
	[ -x "$apk_bin" ] || apk_bin="$(command -v apk || true)"
	[ -x "$apk_bin" ] || die "Host apk binary not found in SDK"

	# Export the SDK's static host apk binary when --export-apk-bin is set
	if [ -n "$EXPORT_APK_BIN" ]; then
		apk_host="$(dirname "$apk_bin")/.apk.bin"
		[ -x "$apk_host" ] || apk_host="$apk_bin"
		mkdir -p "$(dirname -- "$EXPORT_APK_BIN")"
		cp -f "$apk_host" "$EXPORT_APK_BIN"
		chmod 755 "$EXPORT_APK_BIN"
		log "Exported host apk binary to: ${EXPORT_APK_BIN}"
	fi

	# Copy artifacts to dist/<series>/<arch>/, sign packages + packages.adb when key exists, and write SHA256SUMS
	out_dir="${REPO_ROOT}/dist/${OPENWRT_SERIES}/${pkg_arch}"
	mkdir -p "$out_dir"
	rm -f "${out_dir}"/*.apk "${out_dir}/packages.adb" "${out_dir}/SHA256SUMS" "${out_dir}/public-key.pem"
	cp -f "${apk_files[@]}" "${out_dir}/"

	# Sign .apk packages and build packages.adb (signed with SIGN_KEY if present, else unsigned)
	cd "$out_dir"
	if [ -n "$SIGN_KEY" ]; then
		log "Signing .apk package(s) and generating signed packages.adb..."
		for f in ./*.apk; do
			"$apk_bin" adbsign --allow-untrusted --sign-key "$SIGN_KEY" "$f"
		done
		"$apk_bin" mkndx --allow-untrusted --sign-key "$SIGN_KEY" --output packages.adb ./*.apk
		if [ -f "$PUB_KEY" ]; then
			cp -f "$PUB_KEY" "${out_dir}/public-key.pem"
		fi
	else
		log "Generating unsigned packages.adb..."
		"$apk_bin" mkndx --allow-untrusted --output packages.adb ./*.apk
	fi

	# Write SHA256SUMS manifest and list generated artifacts
	sha256sum ./*.apk packages.adb > SHA256SUMS
	log "Success! Package(s) generated in ${out_dir} (arch=${pkg_arch}):"
	ls -lh "$out_dir"
}

# Entrypoint orchestrating arg parsing, package resolution, staging, SDK setup, and build/export.
main() {
	parse_args "$@"
	resolve_packages

	if [ -f "${REPO_ROOT}/keys/private-key.pem" ]; then
		SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
		log "Using signing key: ${SIGN_KEY}"
	fi

	TMP_DIR="$(mktemp -d)"
	if [ "$FORCE_IPV4" -eq 1 ]; then
		mkdir -p "${TMP_DIR}/curl-home"
		printf 'ipv4\n' > "${TMP_DIR}/curl-home/.curlrc"
		export CURL_HOME="${TMP_DIR}/curl-home"
		log "Forcing IPv4 for curl downloads"
	fi

	stage_feed "${TMP_DIR}/openwrt-feed"
	prepare_sdk
	compile_and_export "${TMP_DIR}/openwrt-feed"
}

main "$@"
