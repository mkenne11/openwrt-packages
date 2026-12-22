#!/usr/bin/env bash
# Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) using the native OpenWrt SDK.
# Automatically signs packages with keys/private-key.pem when present and writes outputs to dist/<series>/<arch>/.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
LOG_PREFIX="build-apk"

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

# Default build configuration (OPENWRT_VERSION/JOBS/VERBOSE may be overridden via env)
TARGET_SPEC="$DEFAULT_TARGET"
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

usage() {
	cat <<EOF
Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) into dist/<series>/<arch>/
using the native OpenWrt SDK. Signs automatically when keys/private-key.pem exists.

Usage:
  scripts/build-apk.sh [options]

Options:
  -t, --target <target/subtarget>  mediatek/filogic (default) or mediatek/mt7622
  -p, --package <name|all>         Comma-separated package(s) or 'all' (default: all)
  -o, --openwrt-version <ver>      OpenWrt release version (default: ${DEFAULT_OPENWRT_VERSION})
  -v, --version <pkg=ver,...>      Per-package version override (repeatable; 'latest' or explicit version)
      --no-index                   Skip packages.adb and SHA256SUMS generation (e.g. before publish-feed.sh)
      --no-cache                   Re-download and re-extract the native OpenWrt SDK
      --ipv4                       Force IPv4 for curl downloads
  -h, --help                       Show this help message
EOF
}

parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			-t|--target)          TARGET_SPEC="${2:?missing value for $1}"; shift 2 ;;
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

	target_to_arch "$TARGET_SPEC" >/dev/null \
		|| die "Unsupported --target '${TARGET_SPEC}': only 'mediatek/filogic' and 'mediatek/mt7622' are supported"
	TARGET="${TARGET_SPEC%%/*}"
	SUBTARGET="${TARGET_SPEC#*/}"

	[[ "$OPENWRT_VERSION" =~ ^([0-9]+\.[0-9]+)(\.[0-9]+)?$ ]] \
		|| die "Invalid --openwrt-version '${OPENWRT_VERSION}' (expected e.g. ${DEFAULT_OPENWRT_VERSION})"
	OPENWRT_SERIES="${BASH_REMATCH[1]}"
}

resolve_packages() {
	mapfile -t ALL_PKG_PATHS < <(discover_packages "$REPO_ROOT")
	[ "${#ALL_PKG_PATHS[@]}" -gt 0 ] || die "No OpenWrt packages found under ${REPO_ROOT}/packages/<category>/<package>/Makefile"

	local p req pkg mk pinned_ver resolved
	for p in "${ALL_PKG_PATHS[@]}"; do
		PKG_PATH_BY_NAME["$(basename "$p")"]="$p"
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
			[ -n "$req" ] || continue
			[ -n "${PKG_PATH_BY_NAME[$req]:-}" ] || die "Package '${req}' not found in feed (available: ${ALL_PKG_PATHS[*]})"
			SELECTED_PKGS+=("$req")
		done
	fi
	[ "${#SELECTED_PKGS[@]}" -gt 0 ] || die "No packages selected to build"

	log "Feed '${FEED_NAME}' packages to build: ${SELECTED_PKGS[*]}"

	for pkg in "${SELECTED_PKGS[@]}"; do
		mk="${REPO_ROOT}/${PKG_PATH_BY_NAME[$pkg]}/Makefile"
		pinned_ver="$(makefile_pkg_version "$mk")"
		PINNED_VERSIONS["$pkg"]="$pinned_ver"
		resolved="$(resolve_package_version "$pkg" "$mk" "${VERSION_OVERRIDES[$pkg]:-}")"
		RESOLVED_VERSIONS["$pkg"]="$resolved"
		log "Package '${pkg}': target version ${resolved} (Makefile: ${pinned_ver})"
	done
}

stage_feed() {
	local dest="$1" rel_path pkg pkg_mk target_ver pinned_ver
	local -a sed_args=()
	mkdir -p "$dest"
	for rel_path in "${ALL_PKG_PATHS[@]}"; do
		mkdir -p "${dest}/$(dirname "$rel_path")"
		cp -a "${REPO_ROOT}/${rel_path}" "${dest}/${rel_path}"
	done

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

prepare_sdk() {
	local cmd
	for cmd in curl tar sha256sum make zstd; do
		require_cmd "$cmd"
	done

	local base_url="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"
	local cache_root="${REPO_ROOT}/.build/sdk/${OPENWRT_VERSION}/${TARGET}-${SUBTARGET}"
	local sums_file="${cache_root}/sha256sums"
	mkdir -p "$cache_root"

	log "Fetching OpenWrt ${OPENWRT_VERSION} SDK metadata (${TARGET}/${SUBTARGET})..."
	curl_fetch "${base_url}/sha256sums" -o "$sums_file" \
		|| die "Failed to fetch ${base_url}/sha256sums (verify --openwrt-version and --target)"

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

	if [ "$need_download" -eq 1 ]; then
		log "Downloading ${sdk_archive}..."
		curl -fL "${CURL_RETRY_OPTS[@]}" --progress-bar "${base_url}/${sdk_archive}" -o "$archive_path"
		log "Verifying SHA-256 checksum for ${sdk_archive}..."
		printf '%s  %s\n' "$sdk_sha" "$archive_path" | sha256sum -c -
	fi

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

configure_sdk() {
	local feed_src="$1" pkg
	local -a go_pkgs=()

	cd "$SDK_DIR"
	[ -x "./scripts/feeds" ] || die "./scripts/feeds not found in ${SDK_DIR}"

	log "Registering feed '${FEED_NAME}' via src-cpy (packages feed -> openwrt-${OPENWRT_SERIES})..."
	sed -E \
		-e "/^src-(link|cpy)[[:space:]]+${FEED_NAME}[[:space:]]/d" \
		-e "s|^(src-git[[:space:]]+packages[[:space:]]+[^[:space:]^;]+)\^[0-9a-fA-F]+|\1;openwrt-${OPENWRT_SERIES}|" \
		feeds.conf.default > feeds.conf
	printf 'src-cpy %s %s\n' "$FEED_NAME" "$feed_src" >> feeds.conf
	rm -rf "${SDK_DIR}/tmp/.packageinfo" "${SDK_DIR}/tmp/info"

	log "Updating OpenWrt feeds and installing dependencies..."
	if grep -qE '^[[:space:]]*src-[^[:space:]]+([[:space:]]+--[^[:space:]]+)*[[:space:]]+base[[:space:]]' feeds.conf 2>/dev/null; then
		./scripts/feeds update base packages "$FEED_NAME"
		./scripts/feeds install -p base ca-certificates
	else
		./scripts/feeds update packages "$FEED_NAME"
	fi

	mapfile -t go_pkgs < <(sed -nE 's/^PKG_BUILD_DEPENDS:=//p' "${feed_src}"/packages/*/*/Makefile 2>/dev/null | grep -oE 'golang[0-9.]*' | sort -u)
	if [ "${#go_pkgs[@]}" -gt 0 ]; then
		./scripts/feeds install -p packages "${go_pkgs[@]}"
	fi
	for pkg in "${SELECTED_PKGS[@]}"; do
		./scripts/feeds install -f -p "$FEED_NAME" "$pkg"
	done

	{
		printf 'CONFIG_USE_APK=y\nCONFIG_ALL=n\nCONFIG_ALL_KMODS=n\nCONFIG_ALL_NONSHARED=n\nCONFIG_DEVEL=y\nCONFIG_SIGNED_PACKAGES=n\n'
		for pkg in "${SELECTED_PKGS[@]}"; do
			printf 'CONFIG_PACKAGE_%s=m\n' "$pkg"
		done
	} > .config

	make defconfig
	grep -q '^CONFIG_USE_APK=y' .config || die "CONFIG_USE_APK=y is not active (requires OpenWrt 25.12+ SDK)"
}

compile_packages() {
	local feed_src="$1" pkg pkg_mk
	local -a make_opts=()
	[ "$VERBOSE" -eq 1 ] && make_opts+=(V=s)

	cd "$SDK_DIR"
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
}

export_dist_artifacts() {
	local apk_bin pkg_arch out_dir f
	local -a apk_files=()

	mapfile -t apk_files < <(find "${SDK_DIR}/bin/packages" -path "*/${FEED_NAME}/*.apk" -type f | sort)
	[ "${#apk_files[@]}" -gt 0 ] || die "No .apk packages found under ${SDK_DIR}/bin/packages/*/${FEED_NAME}"

	pkg_arch="$(basename "$(dirname "$(dirname "${apk_files[0]}")")")"
	apk_bin="${SDK_DIR}/staging_dir/host/bin/apk"
	[ -x "$apk_bin" ] || apk_bin="$(command -v apk || true)"
	[ -x "$apk_bin" ] || die "Host apk binary not found in SDK"

	out_dir="${REPO_ROOT}/dist/${OPENWRT_SERIES}/${pkg_arch}"
	mkdir -p "$out_dir"
	rm -f "${out_dir}"/*.apk "${out_dir}/packages.adb" "${out_dir}/SHA256SUMS" "${out_dir}/public-key.pem"
	cp -f "${apk_files[@]}" "${out_dir}/"

	cd "$out_dir"
	if [ -n "$SIGN_KEY" ]; then
		log "Signing .apk package(s)..."
		for f in ./*.apk; do
			"$apk_bin" adbsign --allow-untrusted --sign-key "$SIGN_KEY" "$f"
		done
	fi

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

main() {
	parse_args "$@"
	init_tmp_dir

	if [ "$FORCE_IPV4" -eq 1 ]; then
		mkdir -p "${TMP_DIR}/curl-home"
		printf 'ipv4\n' > "${TMP_DIR}/curl-home/.curlrc"
		export CURL_HOME="${TMP_DIR}/curl-home"
		log "Forcing IPv4 for curl downloads"
	fi

	resolve_packages

	if [ -f "${REPO_ROOT}/keys/private-key.pem" ]; then
		SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
		log "Using signing key: ${SIGN_KEY}"
	fi

	stage_feed "${TMP_DIR}/openwrt-feed"
	prepare_sdk
	configure_sdk "${TMP_DIR}/openwrt-feed"
	compile_packages "${TMP_DIR}/openwrt-feed"
	export_dist_artifacts
}

main "$@"
