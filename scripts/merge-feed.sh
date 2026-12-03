#!/usr/bin/env bash
# Merge newly built OpenWrt APK v3 packages with previously published packages from a live feed URL.
# Verifies retained packages (SHA-256 and ECDSA), prunes old versions, and regenerates packages.adb and SHA256SUMS.
set -euo pipefail

# Default CLI configuration and runtime state
FEED_DIR=""
UPSTREAM_URL=""
APK_BIN=""
KEEP_VERSIONS=5
SIGN_KEY=""
REQUIRE_SIGNING=0
KEYS_DIR=""
TMP_DIR=""

# Print CLI usage and options.
usage() {
	cat <<'EOF'
Merge newly built OpenWrt APK v3 packages with previously published packages
from an upstream feed URL, prune old versions per package, and regenerate
signed packages.adb and SHA256SUMS.

Usage:
  scripts/merge-feed.sh --feed-dir <dir> --apk-bin <path> [options]

Options:
      --feed-dir <dir>        Directory containing newly built *.apk files (required)
      --upstream-url <url>    Existing live feed arch URL (e.g. https://.../25.12/aarch64_cortex-a53)
      --apk-bin <path>        Path to OpenWrt 25.12+ host `apk` v3 binary (required)
      --keep-versions <N>     Max versions to retain per package (default: 5; 0 = keep all)
      --sign-key <path>       ECDSA P-256 private key (.pem); defaults to APK_SIGNING_PRIVATE_KEY
      --require-signing       Fail if no signing key is configured
  -h, --help                  Show this help message
EOF
}

# Print a prefixed informational message to stdout.
log() {
	printf '[merge-feed] %s\n' "$*"
}

# Print a prefixed error message to stderr and exit with status 1.
die() {
	printf '[merge-feed] ERROR: %s\n' "$*" >&2
	exit 1
}

# Verify a required command is available in PATH.
require_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# Remove the temporary working directory on exit.
cleanup() {
	if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
}
trap cleanup EXIT

# Parse and validate CLI flags and required host commands.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			--feed-dir)        FEED_DIR="${2:?missing value for $1}"; shift 2 ;;
			--upstream-url)    UPSTREAM_URL="${2:?missing value for $1}"; shift 2 ;;
			--apk-bin)         APK_BIN="${2:?missing value for $1}"; shift 2 ;;
			--keep-versions)   KEEP_VERSIONS="${2:?missing value for $1}"; shift 2 ;;
			--sign-key)        SIGN_KEY="${2:?missing value for $1}"; shift 2 ;;
			--require-signing) REQUIRE_SIGNING=1; shift ;;
			-h|--help)         usage; exit 0 ;;
			*)                 die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	[ -n "$FEED_DIR" ] || die "Missing required --feed-dir"
	[ -d "$FEED_DIR" ] || die "Feed directory not found: $FEED_DIR"
	[ -n "$APK_BIN" ] || die "Missing required --apk-bin"
	[ -x "$APK_BIN" ] || die "apk binary not executable: $APK_BIN"
	APK_BIN="$(cd -- "$(dirname -- "$APK_BIN")" && pwd)/$(basename -- "$APK_BIN")"

	case "$KEEP_VERSIONS" in
		''|*[!0-9]*) die "--keep-versions must be a non-negative integer (got: $KEEP_VERSIONS)" ;;
	esac

	require_cmd curl
	require_cmd sha256sum
	require_cmd sort
}

# Load and validate the optional ECDSA signing key and derive its public key.
setup_signing_key() {
	if [ -n "$SIGN_KEY" ]; then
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
		die "Signing is required (--require-signing), but no key was provided via --sign-key or APK_SIGNING_PRIVATE_KEY"
	fi

	if [ -n "$SIGN_KEY" ]; then
		require_cmd openssl
		KEYS_DIR="${TMP_DIR}/keys"
		mkdir -p "$KEYS_DIR"
		openssl pkey -in "$SIGN_KEY" -pubout -out "${KEYS_DIR}/feed-public-key.pem" 2>/dev/null \
			|| die "Invalid private signing key (failed openssl pkey validation)"
	fi
}

# Strip the -r<release>.apk suffix to obtain the <pkg>-<version> identifier.
apk_pkg_version() {
	printf '%s\n' "$1" | sed -E 's/-r[0-9]+\.apk$//'
}

# Strip the -<version>-r<release>.apk suffix to obtain the package name.
apk_pkg_name() {
	local base="$1" name
	name="$(printf '%s\n' "$base" | sed -E 's/-[0-9][0-9A-Za-z._~+]*-r[0-9]+\.apk$//')"
	if [ -z "$name" ] || [ "$name" = "$base" ]; then
		printf '%s\n' "${base%.apk}"
	else
		printf '%s\n' "$name"
	fi
}

# Fetch and verify previously published .apk files from the live feed URL.
fetch_upstream_apks() {
	UPSTREAM_URL="${UPSTREAM_URL%/}"
	[ -n "$UPSTREAM_URL" ] || return 0

	shopt -s nullglob
	local -A new_versions=()
	local new_apk new_base
	for new_apk in "${FEED_DIR}"/*.apk; do
		new_base="$(basename -- "$new_apk")"
		new_versions["$(apk_pkg_version "$new_base")"]="$new_base"
	done

	local upstream_sums="${TMP_DIR}/upstream.SHA256SUMS"
	local http_code
	http_code="$(curl -sSL -w '%{http_code}' -o "$upstream_sums" "${UPSTREAM_URL}/SHA256SUMS" || printf '000')"
	if [ "$http_code" != "200" ] || [ ! -s "$upstream_sums" ]; then
		log "No existing upstream feed found at ${UPSTREAM_URL}/SHA256SUMS (HTTP ${http_code}); indexing newly built packages only"
		return 0
	fi

	log "Fetched upstream SHA256SUMS from ${UPSTREAM_URL}/SHA256SUMS"
	local expected_sha fname upstream_pv dl_tmp actual_sha
	while read -r expected_sha fname; do
		[ -n "$expected_sha" ] && [ -n "$fname" ] || continue
		fname="$(basename -- "${fname#\*}")"
		[[ "$fname" == *.apk ]] || continue

		if [ -f "${FEED_DIR}/${fname}" ]; then
			log "Overwriting upstream ${fname} with newly built copy"
			continue
		fi

		upstream_pv="$(apk_pkg_version "$fname")"
		if [ -n "${new_versions[$upstream_pv]:-}" ]; then
			log "Superseding upstream ${fname} with newly built ${new_versions[$upstream_pv]}"
			continue
		fi

		dl_tmp="${TMP_DIR}/${fname}"
		log "Fetching previous package ${fname}..."
		if ! curl -fsSL -R "${UPSTREAM_URL}/${fname}" -o "$dl_tmp"; then
			log "WARNING: Failed to download upstream ${fname}; skipping"
			rm -f "$dl_tmp"
			continue
		fi

		actual_sha="$(sha256sum "$dl_tmp" | awk '{print $1}')"
		if [ "$actual_sha" != "$expected_sha" ]; then
			log "WARNING: SHA-256 mismatch for upstream ${fname}; skipping"
			rm -f "$dl_tmp"
			continue
		fi

		if [ -n "$KEYS_DIR" ] && ! "$APK_BIN" verify --keys-dir "$KEYS_DIR" "$dl_tmp" >/dev/null 2>&1; then
			log "WARNING: ECDSA signature verification failed for upstream ${fname}; skipping"
			rm -f "$dl_tmp"
			continue
		fi

		mv "$dl_tmp" "${FEED_DIR}/${fname}"
		log "Retained previous package ${fname} (SHA-256 & signature verified)"
	done < "$upstream_sums"
}

# Keep only the newest KEEP_VERSIONS packages per package name.
prune_old_versions() {
	shopt -s nullglob
	local -a all_apks=("${FEED_DIR}"/*.apk)
	[ "${#all_apks[@]}" -gt 0 ] || die "No .apk files found in ${FEED_DIR}"
	[ "$KEEP_VERSIONS" -gt 0 ] || return 0

	local -A seen_count=()
	local base pkg_name count
	while IFS= read -r base; do
		[ -n "$base" ] || continue
		pkg_name="$(apk_pkg_name "$base")"
		count=$(( ${seen_count[$pkg_name]:-0} + 1 ))
		seen_count["$pkg_name"]="$count"
		if [ "$count" -gt "$KEEP_VERSIONS" ]; then
			log "Pruning old package (${pkg_name}, >${KEEP_VERSIONS} retained): ${base}"
			rm -f "${FEED_DIR}/${base}"
		fi
	done < <(find "$FEED_DIR" -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort -V -r)
}

# Rebuild packages.adb (signed when configured) and SHA256SUMS over all retained packages.
rebuild_index() {
	shopt -s nullglob
	local -a retained=("${FEED_DIR}"/*.apk)
	[ "${#retained[@]}" -gt 0 ] || die "No .apk files remaining in ${FEED_DIR} after pruning"

	log "Indexing ${#retained[@]} package(s) in ${FEED_DIR}..."
	(
		cd "$FEED_DIR"
		rm -f packages.adb SHA256SUMS
		if [ -n "$SIGN_KEY" ]; then
			"$APK_BIN" mkndx --allow-untrusted --sign-key "$SIGN_KEY" --output packages.adb ./*.apk
			log "Verifying ECDSA signatures on packages.adb and retained .apk files..."
			"$APK_BIN" verify --keys-dir "$KEYS_DIR" packages.adb ./*.apk
		else
			"$APK_BIN" mkndx --allow-untrusted --output packages.adb ./*.apk
		fi
		sha256sum ./*.apk packages.adb > SHA256SUMS
	)

	log "Feed index updated successfully:"
	ls -lh "$FEED_DIR"
}

# Entrypoint orchestrating argument parsing, upstream merge, pruning, and index rebuild.
main() {
	parse_args "$@"
	TMP_DIR="$(mktemp -d)"
	setup_signing_key
	fetch_upstream_apks
	prune_old_versions
	rebuild_index
}

main "$@"
