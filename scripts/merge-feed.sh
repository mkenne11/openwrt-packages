#!/usr/bin/env bash
# Merge newly built OpenWrt APK v3 packages with previously published packages from a live feed URL.
# Verifies retained packages using keys/public-key.pem, prunes old versions, and re-signs packages.adb with keys/private-key.pem.
set -euo pipefail

# Repository paths and default CLI configuration
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

FEED_DIR=""
UPSTREAM_URL=""
APK_BIN=""
KEEP_VERSIONS=5
SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
KEYS_DIR=""
TMP_DIR=""

# Print CLI usage and options.
usage() {
	cat <<'EOF'
Merge newly built OpenWrt APK v3 packages with previously published packages
from an upstream feed URL, prune old versions, and regenerate packages.adb
and SHA256SUMS using keys/{private,public}-key.pem.

Usage:
  scripts/merge-feed.sh --feed-dir <dir> --apk-bin <path> [options]

Options:
      --feed-dir <dir>        Directory containing newly built *.apk files (required)
      --upstream-url <url>    Existing live feed arch URL (e.g. https://.../25.12/aarch64_cortex-a53)
      --apk-bin <path>        Path to OpenWrt 25.12+ host `apk` v3 binary (required)
      --keep-versions <N>     Max versions to retain per package (default: 5; 0 = keep all)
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

# Remove the temporary working directory on exit.
cleanup() {
	if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
}
trap cleanup EXIT

# Parse and validate CLI flags.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			--feed-dir)      FEED_DIR="${2:?missing value for $1}"; shift 2 ;;
			--upstream-url)  UPSTREAM_URL="${2:?missing value for $1}"; shift 2 ;;
			--apk-bin)       APK_BIN="${2:?missing value for $1}"; shift 2 ;;
			--keep-versions) KEEP_VERSIONS="${2:?missing value for $1}"; shift 2 ;;
			-h|--help)       usage; exit 0 ;;
			*)               die "Unknown option: $1 (use --help for usage)" ;;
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
}

# Strip the -<version>-r<release>.apk suffix to obtain the package name.
apk_pkg_name() {
	local base="$1" name
	name="$(printf '%s\n' "$base" | sed -E 's/-[0-9][0-9A-Za-z._~+]*-r[0-9]+\.apk$//')"
	[ -n "$name" ] && [ "$name" != "$base" ] && printf '%s\n' "$name" || printf '%s\n' "${base%.apk}"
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
		new_versions["${new_base%-r*.apk}"]="$new_base"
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

		upstream_pv="${fname%-r*.apk}"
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

# Rebuild packages.adb (signed with keys/private-key.pem when present) and SHA256SUMS.
rebuild_index() {
	shopt -s nullglob
	local -a retained=("${FEED_DIR}"/*.apk)
	[ "${#retained[@]}" -gt 0 ] || die "No .apk files remaining in ${FEED_DIR} after pruning"

	log "Indexing ${#retained[@]} package(s) in ${FEED_DIR}..."
	(
		cd "$FEED_DIR"
		rm -f packages.adb SHA256SUMS
		if [ -f "$SIGN_KEY" ]; then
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

# Entrypoint orchestrating argument parsing, key isolation, upstream merge, pruning, and indexing.
main() {
	parse_args "$@"
	TMP_DIR="$(mktemp -d)"

	if [ -f "$PUB_KEY" ]; then
		KEYS_DIR="${TMP_DIR}/keys"
		mkdir -p "$KEYS_DIR"
		cp -f "$PUB_KEY" "${KEYS_DIR}/public-key.pem"
	fi

	fetch_upstream_apks
	prune_old_versions
	rebuild_index
}

main "$@"
