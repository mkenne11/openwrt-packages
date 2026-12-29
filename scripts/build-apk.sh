#!/usr/bin/env bash
# Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) using the native OpenWrt SDK.
# Automatically signs packages with keys/private-key.pem when present and writes outputs to dist/<series>/<arch>/.
set -euo pipefail

# Resolve repository paths and load shared helper functions
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
LOG_PREFIX="build-apk"

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

# Default build configuration (OPENWRT_VERSION/JOBS/VERBOSE may be overridden via env)
TARGET_SPEC="$DEFAULT_TARGET"
TARGET_EXPLICIT=0
ARCH_SPEC=""
TARGET=""
SUBTARGET=""
OPENWRT_VERSION="${OPENWRT_VERSION:-$DEFAULT_OPENWRT_VERSION}"
OPENWRT_SERIES=""
FEED_NAME="custom"
PACKAGES_SPEC="all"
declare -A VERSION_OVERRIDES=()
declare -A PINNED_VERSIONS=()
declare -A RESOLVED_VERSIONS=()
declare -A PKG_PATH_BY_NAME=()
ALL_PKG_PATHS=()
SELECTED_PKGS=()
SIGN_KEY=""
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
NO_INDEX=0
USE_CACHE=1
FORCE_IPV4=0
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
VERBOSE="${VERBOSE:-0}"
SDK_DIR=""

# Print CLI usage and options.
usage() {
	cat <<EOF
Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) into dist/<series>/<arch>/
using the native OpenWrt SDK. Signs automatically when keys/private-key.pem exists.

Usage:
  scripts/build-apk.sh [options]

Options:
  -t, --target <target/subtarget>  mediatek/filogic (default) or mediatek/mt7622
  -a, --arch <cpu_arch>            Router CPU architecture (e.g. aarch64_cortex-a53; resolves SDK target)
  -p, --package <name|all>         Comma-separated package(s) or 'all' (default: all)
  -o, --openwrt-version <ver>      OpenWrt release version (default: ${DEFAULT_OPENWRT_VERSION})
  -v, --version <pkg=ver,...>      Per-package version override (repeatable; 'latest' or explicit version)
      --no-index                   Skip packages.adb and SHA256SUMS generation (e.g. before publish-feed.sh)
      --no-cache                   Re-download and re-extract the native OpenWrt SDK
      --ipv4                       Force IPv4 for curl downloads
  -h, --help                       Show this help message
EOF
}

# Parse and validate CLI arguments.
parse_args() {
	# Parse CLI flags
	while [ $# -gt 0 ]; do
		case "$1" in
			-t|--target)          TARGET_SPEC="${2:?missing value for $1}"; TARGET_EXPLICIT=1; shift 2 ;;
			-a|--arch)            ARCH_SPEC="${2:?missing value for $1}"; shift 2 ;;
			-p|--package)         PACKAGES_SPEC="${2:?missing value for $1}"; shift 2 ;;
			-o|--openwrt-version) OPENWRT_VERSION="${2:?missing value for $1}"; shift 2 ;;
			-v|--version)         parse_version_overrides "${2:?missing value for $1}" VERSION_OVERRIDES; shift 2 ;;
			--no-index)           NO_INDEX=1; shift ;;
			--no-cache)           USE_CACHE=0; shift ;;
			--ipv4)               FORCE_IPV4=1; shift ;;
			-h|--help)            usage; exit 0 ;;
			*)                    die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	# Resolve representative SDK target when --arch is specified
	if [ -n "$ARCH_SPEC" ]; then
		local resolved_target target_arch
		resolved_target="$(arch_to_target "$ARCH_SPEC")" \
			|| die "Unsupported --arch '${ARCH_SPEC}' (add mapping in scripts/common.sh:arch_to_target)"
		if [ "$TARGET_EXPLICIT" -eq 1 ]; then
			target_arch="$(target_to_arch "$TARGET_SPEC" || true)"
			[ "$target_arch" = "$ARCH_SPEC" ] \
				|| die "Conflicting --target '${TARGET_SPEC}' (arch '${target_arch:-unknown}') and --arch '${ARCH_SPEC}'"
		else
			TARGET_SPEC="$resolved_target"
		fi
	fi

	# Validate target/subtarget specification
	target_to_arch "$TARGET_SPEC" >/dev/null \
		|| die "Unsupported --target '${TARGET_SPEC}' (add mapping in scripts/common.sh:target_to_arch)"
	TARGET="${TARGET_SPEC%%/*}"
	SUBTARGET="${TARGET_SPEC#*/}"

	# Validate OpenWrt release version and extract major.minor series
	[[ "$OPENWRT_VERSION" =~ ^([0-9]+\.[0-9]+)(\.[0-9]+)?$ ]] \
		|| die "Invalid --openwrt-version '${OPENWRT_VERSION}' (expected e.g. ${DEFAULT_OPENWRT_VERSION})"
	OPENWRT_SERIES="${BASH_REMATCH[1]}"
}

# Discover feed packages, filter requested selections, and resolve target versions.
resolve_packages() {
	# Discover all package Makefiles in the feed and index by package name
	mapfile -t ALL_PKG_PATHS < <(discover_packages "$REPO_ROOT")
	[ "${#ALL_PKG_PATHS[@]}" -gt 0 ] || die "No OpenWrt packages found under ${REPO_ROOT}/packages/<category>/<package>/Makefile"

	local p req pkg mk pinned_ver resolved
	for p in "${ALL_PKG_PATHS[@]}"; do
		PKG_PATH_BY_NAME["$(basename "$p")"]="$p"
	done

	# Select all packages or the comma-separated subset requested via --package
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

	# Resolve target build version for each selected package
	for pkg in "${SELECTED_PKGS[@]}"; do
		mk="${REPO_ROOT}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		pinned_ver="$(makefile_pkg_version "$mk")"
		PINNED_VERSIONS["$pkg"]="$pinned_ver"
		resolved="$(resolve_package_version "$pkg" "$mk" "${VERSION_OVERRIDES[$pkg]:-}")"
		RESOLVED_VERSIONS["$pkg"]="$resolved"
		log "Package '${pkg}': target version ${resolved} (Makefile: ${pinned_ver})"
	done
}

# Copy feed packages to a staging directory and apply version/release overrides.
stage_feed() {
	local dest="$1" rel_path pkg pkg_mk target_ver pinned_ver
	local -a sed_args=()

	# Copy all feed package directories into the staging tree
	mkdir -p "$dest"
	for rel_path in "${ALL_PKG_PATHS[@]}"; do
		mkdir -p "${dest}/$(dirname "$rel_path")"
		cp -a "${REPO_ROOT}/${rel_path}" "${dest}/${rel_path}"
	done

	# Pin PKG_RELEASE:=1 and apply resolved PKG_VERSION overrides in staged Makefiles
	for pkg in "${SELECTED_PKGS[@]}"; do
		pkg_mk="${dest}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		[ -f "$pkg_mk" ] || continue

		sed_args=(-e 's|^PKG_RELEASE:=.*|PKG_RELEASE:=1|')
		target_ver="${RESOLVED_VERSIONS[$pkg]:-}"
		pinned_ver="${PINNED_VERSIONS[$pkg]:-}"
		if [ -n "$target_ver" ] && [ "$target_ver" != "$pinned_ver" ]; then
			log "Overriding staged ${pkg} PKG_VERSION=${target_ver} (PKG_HASH:=skip)"
			sed_args+=(
				-e "s|^PKG_VERSION:=.*|PKG_VERSION:=${target_ver}|"
				-e 's|^PKG_HASH:=.*|PKG_HASH:=skip|'
				-e 's|^PKG_MIRROR_HASH:=.*|PKG_MIRROR_HASH:=skip|'
			)
		fi
		sed -i -E "${sed_args[@]}" "$pkg_mk"
	done
}

# Download, verify, and extract the native OpenWrt SDK for the target release.
prepare_sdk() {
	# Verify required host utilities are installed
	local cmd
	for cmd in curl tar sha256sum make zstd; do
		require_cmd "$cmd"
	done

	# Fetch upstream sha256sums and locate the SDK archive filename and digest
	local base_url="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"
	local cache_root="${REPO_ROOT}/.build/sdk/${OPENWRT_VERSION}/${TARGET}-${SUBTARGET}"
	local sums_file="${cache_root}/sha256sums"
	mkdir -p "$cache_root"

	log "Fetching OpenWrt ${OPENWRT_VERSION} SDK metadata (${TARGET}/${SUBTARGET})..."
	curl_fetch "${base_url}/sha256sums" -o "$sums_file" \
		|| die "Failed to fetch ${base_url}/sha256sums (verify --openwrt-version and --target)"

	# Extract the SDK tarball filename and SHA-256 digest from sha256sums
	local sdk_sha="" sdk_archive=""
	read -r sdk_sha sdk_archive < <(
		awk -v prefix="openwrt-sdk-${OPENWRT_VERSION}-" '
			index($2, prefix) > 0 && $2 ~ /\.tar\.(zst|xz)$/ { sub(/^\*/, "", $2); print $1, $2; exit }
		' "$sums_file"
	) || true
	[ -n "$sdk_archive" ] || die "Could not locate openwrt-sdk-${OPENWRT_VERSION} tarball in sha256sums"

	# Verify any cached SDK archive against live sha256sums; re-download on miss or mismatch
	local archive_path="${cache_root}/${sdk_archive}"
	local need_download=1
	if [ "$USE_CACHE" -eq 1 ] && [ -f "$archive_path" ]; then
		log "Verifying cached SDK archive: ${archive_path}"
		if printf '%s  %s\n' "$sdk_sha" "$archive_path" | sha256sum -c - >/dev/null 2>&1; then
			log "Cached SDK archive checksum verified."
			need_download=0
		else
			log "WARNING: Cached SDK archive checksum mismatch; re-downloading..."
			rm -f "$archive_path"
		fi
	fi

	# Download and checksum-verify the SDK tarball when not cached
	if [ "$need_download" -eq 1 ]; then
		log "Downloading ${sdk_archive}..."
		curl -fL "${CURL_RETRY_OPTS[@]}" --progress-bar "${base_url}/${sdk_archive}" -o "$archive_path"
		log "Verifying SHA-256 checksum for ${sdk_archive}..."
		printf '%s  %s\n' "$sdk_sha" "$archive_path" | sha256sum -c -
	fi

	# Extract the SDK tarball when cache is disabled or not yet unpacked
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

# Register the staged feed in the SDK, install dependencies, and generate .config.
configure_sdk() {
	local feed_src="$1" pkg
	local -a go_pkgs=()

	cd "$SDK_DIR"
	[ -x "./scripts/feeds" ] || die "./scripts/feeds not found in ${SDK_DIR}"

	# Configure feeds.conf with the local src-cpy feed and series-tracked packages feed
	log "Registering feed '${FEED_NAME}' via src-cpy (packages feed -> openwrt-${OPENWRT_SERIES})..."
	sed -E \
		-e "/^src-(link|cpy)[[:space:]]+${FEED_NAME}[[:space:]]/d" \
		-e "s|^(src-git[[:space:]]+packages[[:space:]]+[^[:space:]^;]+)\^[0-9a-fA-F]+|\1;openwrt-${OPENWRT_SERIES}|" \
		feeds.conf.default > feeds.conf
	printf 'src-cpy %s %s\n' "$FEED_NAME" "$feed_src" >> feeds.conf
	rm -rf "${SDK_DIR}/tmp/.packageinfo" "${SDK_DIR}/tmp/info"

	# Update upstream and custom feeds and install base runtime dependencies
	log "Updating OpenWrt feeds and installing dependencies..."
	if grep -qE '^[[:space:]]*src-[^[:space:]]+([[:space:]]+--[^[:space:]]+)*[[:space:]]+base[[:space:]]' feeds.conf 2>/dev/null; then
		./scripts/feeds update base packages "$FEED_NAME"
		./scripts/feeds install -p base ca-certificates
	else
		./scripts/feeds update packages "$FEED_NAME"
	fi

	# Install required Go toolchains and selected custom feed packages
	mapfile -t go_pkgs < <(sed -nE 's/^PKG_BUILD_DEPENDS:=//p' "${feed_src}"/packages/*/*/Makefile 2>/dev/null | grep -oE 'golang[0-9.]*' | sort -u)
	if [ "${#go_pkgs[@]}" -gt 0 ]; then
		./scripts/feeds install -p packages "${go_pkgs[@]}"
	fi
	for pkg in "${SELECTED_PKGS[@]}"; do
		./scripts/feeds install -f -p "$FEED_NAME" "$pkg"
	done

	# Generate minimal APK v3 SDK .config and run defconfig
	{
		printf 'CONFIG_USE_APK=y\nCONFIG_ALL=n\nCONFIG_ALL_KMODS=n\nCONFIG_ALL_NONSHARED=n\nCONFIG_DEVEL=y\nCONFIG_SIGNED_PACKAGES=n\n'
		for pkg in "${SELECTED_PKGS[@]}"; do
			printf 'CONFIG_PACKAGE_%s=m\n' "$pkg"
		done
	} > .config

	make defconfig
	grep -q '^CONFIG_USE_APK=y' .config || die "CONFIG_USE_APK=y is not active (requires OpenWrt 25.12+ SDK)"
}

# Download sources and compile each selected package into an .apk artifact.
compile_packages() {
	local feed_src="$1" pkg pkg_mk
	local -a make_opts=()
	[ "$VERBOSE" -eq 1 ] && make_opts+=(V=s)

	# Clean previous feed outputs and build each selected package
	cd "$SDK_DIR"
	rm -rf "${SDK_DIR}"/bin/packages/*/"${FEED_NAME}"
	for pkg in "${SELECTED_PKGS[@]}"; do
		# Remove cached source tarballs when hash checking is skipped
		pkg_mk="${feed_src}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		if [ -f "$pkg_mk" ] && grep -qE '^PKG_(MIRROR_)?HASH:=skip$' "$pkg_mk"; then
			rm -f "${SDK_DIR}/dl/${pkg}"-*.tar.*
		fi

		# Download sources and compile; retry with -j1 V=s on failure for diagnostics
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
}

# Copy built .apk files to dist/<series>/<arch>/, sign them, and generate packages.adb.
export_dist_artifacts() {
	local apk_bin pkg_arch out_dir f
	local -a apk_files=()

	# Locate compiled .apk files and the host apk v3 binary
	mapfile -t apk_files < <(find "${SDK_DIR}/bin/packages" -path "*/${FEED_NAME}/*.apk" -type f | sort)
	[ "${#apk_files[@]}" -gt 0 ] || die "No .apk packages found under ${SDK_DIR}/bin/packages/*/${FEED_NAME}"

	pkg_arch="$(basename "$(dirname "$(dirname "${apk_files[0]}")")")"
	apk_bin="${SDK_DIR}/staging_dir/host/bin/apk"
	[ -x "$apk_bin" ] || apk_bin="$(command -v apk || true)"
	[ -x "$apk_bin" ] || die "Host apk binary not found in SDK"

	# Populate the output directory with freshly built .apk files
	out_dir="${REPO_ROOT}/dist/${OPENWRT_SERIES}/${pkg_arch}"
	mkdir -p "$out_dir"
	rm -f "${out_dir}"/*.apk "${out_dir}/packages.adb" "${out_dir}/SHA256SUMS" "${out_dir}/public-key.pem"
	cp -f "${apk_files[@]}" "${out_dir}/"

	# Sign each .apk package when a private key is available
	cd "$out_dir"
	if [ -n "$SIGN_KEY" ]; then
		log "Signing .apk package(s)..."
		for f in ./*.apk; do
			"$apk_bin" adbsign --allow-untrusted --sign-key "$SIGN_KEY" "$f"
		done
	fi

	# Generate packages.adb index and SHA256SUMS unless --no-index was passed
	if [ "$NO_INDEX" -eq 0 ]; then
		if [ -n "$SIGN_KEY" ]; then
			log "Generating signed packages.adb..."
			[ -f "$PUB_KEY" ] && cp -f "$PUB_KEY" "${out_dir}/public-key.pem"
		else
			log "Generating unsigned packages.adb..."
		fi
		apk_mkndx "$apk_bin" "$SIGN_KEY" packages.adb ./*.apk
		sha256sum ./*.apk packages.adb > SHA256SUMS
	fi

	log "Success! Package(s) generated in ${out_dir} (arch=${pkg_arch}):"
	ls -lh "$out_dir"
}

# Entrypoint orchestrating argument parsing, SDK setup, compilation, and artifact export.
main() {
	parse_args "$@"
	init_tmp_dir

	# Force IPv4 for curl via an isolated .curlrc when requested
	if [ "$FORCE_IPV4" -eq 1 ]; then
		mkdir -p "${TMP_DIR}/curl-home"
		printf 'ipv4\n' > "${TMP_DIR}/curl-home/.curlrc"
		export CURL_HOME="${TMP_DIR}/curl-home"
		log "Forcing IPv4 for curl downloads"
	fi

	# Resolve target packages and detect optional ECDSA signing key
	resolve_packages

	if [ -f "${REPO_ROOT}/keys/private-key.pem" ]; then
		SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
		log "Using signing key: ${SIGN_KEY}"
	fi

	# Run feed staging, SDK build, and artifact export pipeline
	stage_feed "${TMP_DIR}/openwrt-feed"
	prepare_sdk
	configure_sdk "${TMP_DIR}/openwrt-feed"
	compile_packages "${TMP_DIR}/openwrt-feed"
	export_dist_artifacts
}

main "$@"
