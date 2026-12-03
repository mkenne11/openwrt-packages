#!/usr/bin/env bash
# Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) from this feed via Docker or native SDK.
# Supports both GitHub Actions workflows (CI/publish) and local CLI/Makefile builds.
# Outputs architecture-indexed packages, optional ECDSA signatures, and SHA256SUMS to dist/<series>/<arch>/.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

# Defaults (JOBS and VERBOSE may also be overridden via environment variables)
TARGET_SPEC="mediatek/filogic"
BUILD_MODE="docker"
OPENWRT_VERSION="25.12.6"
OPENWRT_SERIES=""
FEED_NAME="custom"
PACKAGES_SPEC="all"
CTRLD_VERSION=""
SIGN_KEY=""
PUB_KEY=""
GENERATE_KEY=0
REQUIRE_SIGNING=0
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
Build OpenWrt 25.12+ APK v3 packages (.apk + packages.adb) from this feed.

Registers this repository into the OpenWrt SDK as a local feed (src-cpy) and
writes architecture-indexed outputs to dist/<series>/<arch>/.

Usage:
  scripts/build-apk.sh [options]

Options:
  -t, --target <target/subtarget>  OpenWrt target (default: mediatek/filogic)
                                   Supported: mediatek/filogic, mediatek/mt7622
  -p, --package <name|all>         Package(s) to build, comma-separated or 'all' (default: all)
  -m, --mode <docker|sdk>          Build backend: docker (default) or native sdk tarball
  -o, --openwrt-version <ver>      OpenWrt release for native sdk mode (default: 25.12.6)
      --openwrt-series <series>    OpenWrt series label & Docker SDK tag (default: derived, e.g. 25.12)
  -v, --ctrld-version <ver>        ctrld PKG_VERSION: 'latest' (default), 'pinned', or explicit version
      --sign-key <path>            ECDSA P-256 private key (.pem); defaults to APK_SIGNING_PRIVATE_KEY
      --generate-key               Generate keys/{private,public}-key.pem if missing and sign
      --require-signing            Fail if no valid signing key is configured
      --export-apk-bin <path>      Export the SDK's static host `apk` v3 binary to <path>
      --no-cache                   Disable Docker download volume / native SDK caching
      --ipv4                       Force IPv4 for curl downloads
  -h, --help                       Show this help message

Environment:
  APK_SIGNING_PRIVATE_KEY          PEM-encoded ECDSA P-256 private key (used in CI)
  JOBS                             Parallel make jobs (default: nproc)
  VERBOSE                          Set to 1 for verbose OpenWrt make output (V=s)

Examples:
  ./scripts/build-apk.sh --target mediatek/filogic
  ./scripts/build-apk.sh --target mediatek/mt7622 --generate-key
  ./scripts/build-apk.sh --mode sdk --target mediatek/filogic --ipv4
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
			--sign-key)           SIGN_KEY="${2:?missing value for $1}"; shift 2 ;;
			--generate-key)       GENERATE_KEY=1; shift ;;
			--require-signing)    REQUIRE_SIGNING=1; shift ;;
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
		*)
			die "Unsupported --target '${TARGET_SPEC}': only 'mediatek/filogic' and 'mediatek/mt7622' are supported"
			;;
	esac

	case "$BUILD_MODE" in
		docker|sdk) ;;
		*) die "Unsupported --mode '${BUILD_MODE}': expected 'docker' or 'sdk'" ;;
	esac

	if [ -z "$OPENWRT_SERIES" ]; then
		OPENWRT_SERIES="$(printf '%s\n' "$OPENWRT_VERSION" | awk -F. '{print $1 "." $2}')"
	fi
}

# Find all OpenWrt package directories (<category>/<package>) in the repository.
discover_feed_packages() {
	local mf pkg_dir
	while IFS= read -r mf; do
		if grep -qE 'call (BuildPackage|KernelPackage)' "$mf"; then
			pkg_dir="${mf#"${REPO_ROOT}/"}"
			printf '%s\n' "${pkg_dir%/Makefile}"
		fi
	done < <(find "$REPO_ROOT" -mindepth 3 -maxdepth 3 -name Makefile \
		-not -path "${REPO_ROOT}/.*/*" \
		-not -path "${REPO_ROOT}/dist/*" \
		-not -path "${REPO_ROOT}/public/*" \
		-not -path "${REPO_ROOT}/scripts/*" \
		-not -path "${REPO_ROOT}/keys/*" | sort)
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

	local -a selected=()
	local p req found pkg
	if [ "$PACKAGES_SPEC" = "all" ]; then
		for p in "${ALL_PKG_PATHS[@]}"; do
			selected+=("$(basename "$p")")
		done
	else
		local -a requested=()
		IFS=',' read -r -a requested <<< "$PACKAGES_SPEC"
		for req in "${requested[@]}"; do
			found=0
			for p in "${ALL_PKG_PATHS[@]}"; do
				if [ "$(basename "$p")" = "$req" ]; then
					selected+=("$req")
					found=1
					break
				fi
			done
			[ "$found" -eq 1 ] || die "Requested package '${req}' not found in feed (available: ${ALL_PKG_PATHS[*]})"
		done
	fi

	SELECTED_PKGS_STR="${selected[*]}"
	log "Feed '${FEED_NAME}' packages to build: ${SELECTED_PKGS_STR}"

	for pkg in "${selected[@]}"; do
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

# Load, generate, or validate the ECDSA P-256 signing key and derive its public key.
setup_signing_key() {
	if [ "$GENERATE_KEY" -eq 1 ]; then
		require_cmd openssl
		local keys_dir="${REPO_ROOT}/keys"
		mkdir -p "$keys_dir"
		SIGN_KEY="${SIGN_KEY:-${keys_dir}/private-key.pem}"
		PUB_KEY="${keys_dir}/public-key.pem"
		if [ ! -f "$SIGN_KEY" ]; then
			log "Generating ECDSA NIST P-256 signing keypair in ${keys_dir}/"
			openssl ecparam -name prime256v1 -genkey -noout -out "$SIGN_KEY"
			chmod 600 "$SIGN_KEY"
		fi
		openssl pkey -in "$SIGN_KEY" -pubout -out "$PUB_KEY" 2>/dev/null \
			|| die "Invalid ECDSA private key: $SIGN_KEY"
		log "Using signing key: ${SIGN_KEY} (public key: ${PUB_KEY})"
	elif [ -n "$SIGN_KEY" ]; then
		[ -f "$SIGN_KEY" ] || die "Signing key not found: $SIGN_KEY"
		SIGN_KEY="$(cd -- "$(dirname -- "$SIGN_KEY")" && pwd)/$(basename -- "$SIGN_KEY")"
	elif [ -n "${APK_SIGNING_PRIVATE_KEY:-}" ]; then
		SIGN_KEY="${TMP_DIR}/env-private-key.pem"
		(
			umask 077
			printf '%s\n' "$APK_SIGNING_PRIVATE_KEY" | tr -d '\r' > "$SIGN_KEY"
		)
		log "Loaded APK signing private key from APK_SIGNING_PRIVATE_KEY"
	fi

	if [ "$REQUIRE_SIGNING" -eq 1 ] && [ -z "$SIGN_KEY" ]; then
		die "APK signing is required (--require-signing), but no key was provided via --sign-key, --generate-key, or APK_SIGNING_PRIVATE_KEY"
	fi

	if [ -n "$SIGN_KEY" ] && [ -z "$PUB_KEY" ] && command -v openssl >/dev/null 2>&1; then
		PUB_KEY="${TMP_DIR}/derived-public-key.pem"
		openssl pkey -in "$SIGN_KEY" -pubout -out "$PUB_KEY" 2>/dev/null \
			|| die "Invalid private signing key (failed openssl pkey validation)"
		local repo_pub="${REPO_ROOT}/keys/public-key.pem"
		if [ -f "$repo_pub" ] && ! cmp -s "$PUB_KEY" "$repo_pub"; then
			if [ "$REQUIRE_SIGNING" -eq 1 ]; then
				die "Signing private key does not match committed ${repo_pub}"
			fi
			log "WARNING: signing private key does not match ${repo_pub}"
		fi
	fi
}

# Stage a clean copy of feed packages so the SDK never scans .build/, .git/, or dist/
stage_feed_dir() {
	local dest="$1" rel_path
	mkdir -p "$dest"
	for rel_path in "${ALL_PKG_PATHS[@]}"; do
		mkdir -p "${dest}/$(dirname "$rel_path")"
		cp -a "${REPO_ROOT}/${rel_path}" "${dest}/${rel_path}"
	done
	chmod -R a+rX "$dest"
}

# Generate the inner build runner executed inside either Docker SDK or native SDK
generate_sdk_runner() {
	local runner_path="$1"
	cat <<'EOF' > "$runner_path"
#!/usr/bin/env bash
set -euo pipefail

SDK_DIR="${SDK_DIR:-/builder}"
FEED_SRC="${FEED_SRC:-/tmp/openwrt-feed}"
FEED_NAME="${FEED_NAME:-custom}"
PACKAGES_LIST="${PACKAGES_LIST:-ctrld}"
EXPORT_DIR="${EXPORT_DIR:-/builder/export}"
SIGN_KEY_FILE="${SIGN_KEY_FILE:-}"
CTRLD_VERSION="${CTRLD_VERSION:-}"
JOBS="${JOBS:-4}"
VERBOSE="${VERBOSE:-0}"

cd "$SDK_DIR"

# OpenWrt 25.12 Docker SDK containers start lean and fetch the SDK via setup.sh
if [ ! -d "./scripts" ] && [ -x "./setup.sh" ]; then
	for attempt in 1 2 3 4 5; do
		echo "[sdk] Running ./setup.sh (attempt ${attempt}/5)..."
		if ./setup.sh; then
			break
		fi
		rc=$?
		[ "$attempt" -lt 5 ] || { echo "[sdk] ERROR: ./setup.sh failed after 5 attempts (exit ${rc})" >&2; exit "$rc"; }
		delay=$((attempt * 10))
		echo "[sdk] WARNING: ./setup.sh failed (exit ${rc}); retrying in ${delay}s..." >&2
		rm -f ./openwrt-sdk-*.tar.* ./sha256sums ./sha256sums.asc
		sleep "$delay"
	done
fi

[ -x "./scripts/feeds" ] || { echo "[sdk] ERROR: ./scripts/feeds not found in $SDK_DIR" >&2; exit 1; }

# Ensure FEED_SRC is writable by the SDK user (docker cp preserves host UID)
if [ ! -w "$FEED_SRC" ] || { [ -d "${FEED_SRC}/net/ctrld" ] && [ ! -w "${FEED_SRC}/net/ctrld" ]; }; then
	WRITABLE_FEED_SRC="$(mktemp -d)"
	trap 'rm -rf "$WRITABLE_FEED_SRC"' EXIT
	cp -r "${FEED_SRC}/." "${WRITABLE_FEED_SRC}/"
	chmod -R u+rwX "$WRITABLE_FEED_SRC"
	FEED_SRC="$WRITABLE_FEED_SRC"
fi

read -r -a PKGS <<< "$PACKAGES_LIST"

# Apply optional ctrld version override and enforce PKG_RELEASE:=1 on the staged copy
CTRLD_MK="${FEED_SRC}/net/ctrld/Makefile"
if [ -n "$CTRLD_VERSION" ] && [ -f "$CTRLD_MK" ]; then
	CURRENT_VERSION="$(sed -nE 's|^PKG_VERSION:=(.*)$|\1|p' "$CTRLD_MK" | head -n 1)"
	echo "[sdk] Overriding ctrld PKG_VERSION=${CTRLD_VERSION}"
	sed -i -E "s|^PKG_VERSION:=.*|PKG_VERSION:=${CTRLD_VERSION}|" "$CTRLD_MK"
	if [ "$CTRLD_VERSION" != "$CURRENT_VERSION" ]; then
		echo "[sdk] Setting ctrld PKG_HASH:=skip for unpinned version override"
		sed -i -E "s|^PKG_HASH:=.*|PKG_HASH:=skip|" "$CTRLD_MK"
	fi
fi

for pkg in "${PKGS[@]}"; do
	pkg_mk="$(find "$FEED_SRC" -mindepth 3 -maxdepth 3 -path "*/${pkg}/Makefile" | head -n 1 || true)"
	[ -n "$pkg_mk" ] && sed -i -E 's|^PKG_RELEASE:=.*|PKG_RELEASE:=1|' "$pkg_mk"
done

# Register staged feed via src-cpy for clean origin metadata (feeds/<name>/<pkg>)
echo "[sdk] Registering feed '${FEED_NAME}' via src-cpy (${FEED_SRC})..."
cp -f feeds.conf.default feeds.conf
grep -vE "^src-(link|cpy)[[:space:]]+${FEED_NAME}[[:space:]]" feeds.conf > feeds.conf.tmp || true
mv feeds.conf.tmp feeds.conf
printf 'src-cpy %s %s\n' "$FEED_NAME" "$FEED_SRC" >> feeds.conf

rm -rf "${SDK_DIR}/tmp/.packageinfo" "${SDK_DIR}/tmp/info"

echo "[sdk] Updating OpenWrt feeds and installing packages..."
if grep -qE '^[[:space:]]*src-[^[:space:]]+[[:space:]]+base[[:space:]]' feeds.conf.default 2>/dev/null; then
	./scripts/feeds update base packages "$FEED_NAME"
	./scripts/feeds install -p base ca-certificates
else
	./scripts/feeds update packages "$FEED_NAME"
fi
./scripts/feeds install -p packages golang
for pkg in "${PKGS[@]}"; do
	./scripts/feeds install -f -p "$FEED_NAME" "$pkg"
done

{
	cat <<'CFG'
CONFIG_USE_APK=y
CONFIG_ALL=n
CONFIG_ALL_KMODS=n
CONFIG_ALL_NONSHARED=n
CONFIG_DEVEL=y
CONFIG_SIGNED_PACKAGES=n
CFG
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

rm -rf "$EXPORT_DIR"
mkdir -p "$EXPORT_DIR"

mapfile -t APK_FILES < <(find "${SDK_DIR}/bin/packages" -path "*/${FEED_NAME}/*.apk" -type f | sort)
[ "${#APK_FILES[@]}" -gt 0 ] || { echo "[sdk] ERROR: No .apk packages found under ${SDK_DIR}/bin/packages/*/${FEED_NAME}" >&2; exit 1; }

PKG_ARCH="$(basename "$(dirname "$(dirname "${APK_FILES[0]}")")")"
printf '%s\n' "$PKG_ARCH" > "${EXPORT_DIR}/.arch"
cp -f "${APK_FILES[@]}" "${EXPORT_DIR}/"

APK_BIN="${SDK_DIR}/staging_dir/host/bin/apk"
[ -x "$APK_BIN" ] || APK_BIN="$(command -v apk || true)"

cd "$EXPORT_DIR"
if [ -x "$APK_BIN" ]; then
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
elif [ -n "$SIGN_KEY_FILE" ]; then
	echo "[sdk] ERROR: host apk binary not found; cannot sign packages." >&2
	exit 1
else
	echo "[sdk] WARNING: host apk binary not found; skipping packages.adb generation." >&2
fi

SUM_FILES=(*.apk)
[ -f packages.adb ] && SUM_FILES+=(packages.adb)
sha256sum "${SUM_FILES[@]}" > SHA256SUMS

if [ -x "$(dirname "$APK_BIN")/.apk.bin" ]; then
	cp -f "$(dirname "$APK_BIN")/.apk.bin" "${EXPORT_DIR}/.apk-host"
elif [ -x "$APK_BIN" ]; then
	cp -f "$APK_BIN" "${EXPORT_DIR}/.apk-host"
fi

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
		-e "CTRLD_VERSION=${CTRLD_VERSION}"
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
	require_cmd curl
	require_cmd tar
	require_cmd sha256sum
	require_cmd make
	require_cmd zstd

	local base_url="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"
	local cache_root="${REPO_ROOT}/.build/sdk/${OPENWRT_VERSION}/${TARGET}-${SUBTARGET}"
	mkdir -p "$cache_root"

	log "Fetching OpenWrt ${OPENWRT_VERSION} SDK metadata from ${base_url}/sha256sums"
	local sums_file="${cache_root}/sha256sums"
	curl -fsSL "${base_url}/sha256sums" -o "$sums_file" \
		|| die "Failed to fetch ${base_url}/sha256sums (verify --openwrt-version and --target)"

	local sdk_line sdk_sha sdk_archive
	sdk_line="$(grep -E "openwrt-sdk-${OPENWRT_VERSION}-.*\.tar\.(zst|xz)$" "$sums_file" | head -n 1 || true)"
	[ -n "$sdk_line" ] || die "Could not locate openwrt-sdk-${OPENWRT_VERSION} tarball in sha256sums"

	sdk_sha="$(printf '%s\n' "$sdk_line" | awk '{print $1}')"
	sdk_archive="$(printf '%s\n' "$sdk_line" | awk '{print $2}' | sed 's/^\*//')"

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
	CTRLD_VERSION="$CTRLD_VERSION" \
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

	if [ -n "$PUB_KEY" ] && [ -f "$PUB_KEY" ] && [ "$PUB_KEY" != "${out_dir}/public-key.pem" ]; then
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

	CLEANUP_TMP_DIR="$(mktemp -d)"
	TMP_DIR="$CLEANUP_TMP_DIR"
	STAGED_EXPORT_DIR="${TMP_DIR}/export"
	mkdir -p "$STAGED_EXPORT_DIR"

	setup_signing_key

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
