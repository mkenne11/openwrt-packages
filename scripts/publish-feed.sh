#!/usr/bin/env bash
# Assemble, merge, verify, prune, sign, and generate HTML indexes for the GitHub Pages APK v3 feed.
set -euo pipefail
shopt -s nullglob

# Repository paths and default CLI configuration
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

STAGING_DIR=""
PUBLIC_DIR=""
APK_BIN=""
UPSTREAM_BASE_URL=""
KEEP_VERSIONS=5
SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
KEYS_DIR=""
TMP_DIR=""

# Print CLI usage and options.
usage() {
	cat <<'EOF'
Assemble newly built OpenWrt APK v3 packages into a GitHub Pages feed directory,
merge/verify previously published packages, prune old versions, rebuild signed
packages.adb + SHA256SUMS, and generate 3-level static HTML index pages.

Usage:
  scripts/publish-feed.sh --public-dir <dir> --apk-bin <path> [options]

Options:
      --staging-dir <dir>        CI artifact dir containing apk-<series>-<target>/<arch>/*.apk
      --public-dir <dir>         Target GitHub Pages feed output directory (required)
      --apk-bin <path>           Path to OpenWrt 25.12+ host `apk` v3 binary (required)
      --upstream-base-url <url>  Existing live Pages base URL (e.g. https://user.github.io/repo)
      --keep-versions <N>        Max versions retained per package (default: 5; 0 = keep all)
  -h, --help                     Show this help message
EOF
}

# Prefixed logging and fatal error helpers.
log() { printf '[publish-feed] %s\n' "$*"; }
die() { printf '[publish-feed] ERROR: %s\n' "$*" >&2; exit 1; }

# Remove temporary working directory on exit.
cleanup() {
	if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
}
trap cleanup EXIT

# Parse, normalize, and validate CLI flags and required paths.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			--staging-dir)       STAGING_DIR="${2:?missing value for $1}"; shift 2 ;;
			--public-dir)        PUBLIC_DIR="${2:?missing value for $1}"; shift 2 ;;
			--apk-bin)           APK_BIN="${2:?missing value for $1}"; shift 2 ;;
			--upstream-base-url) UPSTREAM_BASE_URL="${2:?missing value for $1}"; shift 2 ;;
			--keep-versions)     KEEP_VERSIONS="${2:?missing value for $1}"; shift 2 ;;
			-h|--help)           usage; exit 0 ;;
			*)                   die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	# Ensure --public-dir is provided, created, and resolved to an absolute path
	[ -n "$PUBLIC_DIR" ] || die "--public-dir is required"
	mkdir -p "$PUBLIC_DIR"
	PUBLIC_DIR="$(cd -- "$PUBLIC_DIR" && pwd)"

	# Validate optional --staging-dir and resolve to an absolute path
	if [ -n "$STAGING_DIR" ]; then
		[ -d "$STAGING_DIR" ] || die "Staging directory not found: ${STAGING_DIR}"
		STAGING_DIR="$(cd -- "$STAGING_DIR" && pwd)"
	fi

	# Validate --apk-bin, --keep-versions integer, and strip trailing slash from upstream URL
	[ -n "$APK_BIN" ] && [ -x "$APK_BIN" ] || die "Executable --apk-bin path is required"
	APK_BIN="$(cd -- "$(dirname -- "$APK_BIN")" && pwd)/$(basename -- "$APK_BIN")"

	case "$KEEP_VERSIONS" in
		''|*[!0-9]*) die "--keep-versions must be a non-negative integer (got: $KEEP_VERSIONS)" ;;
	esac
	UPSTREAM_BASE_URL="${UPSTREAM_BASE_URL%/}"
}

# Copy newly built CI .apk artifacts into public/<series>/<arch>/ and publish public-key.pem.
stage_artifacts() {
	if [ -n "$STAGING_DIR" ]; then
		local target_dir dir_base series arch_dir arch
		local -a apks=()
		for target_dir in "${STAGING_DIR}"/apk-*; do
			[ -d "$target_dir" ] || continue
			dir_base="${target_dir##*/apk-}"
			series="${dir_base%%-*}"
			for arch_dir in "${target_dir}"/*; do
				[ -d "$arch_dir" ] || continue
				arch="$(basename -- "$arch_dir")"
				apks=("${arch_dir}"/*.apk)
				[ "${#apks[@]}" -gt 0 ] || continue
				mkdir -p "${PUBLIC_DIR}/${series}/${arch}"
				cp -pf "${apks[@]}" "${PUBLIC_DIR}/${series}/${arch}/"
			done
		done
	fi
	# Publish public signing key at the feed root
	if [ -f "$PUB_KEY" ]; then
		cp -f "$PUB_KEY" "${PUBLIC_DIR}/public-key.pem"
	fi
}

# Merge verified upstream APKs, prune old versions, and rebuild signed packages.adb + SHA256SUMS.
merge_and_index_arch() {
	local series="$1" arch="$2"
	local feed_dir="${PUBLIC_DIR}/${series}/${arch}"
	local upstream_url=""

	# Fetch previously published APKs from the live feed, verifying SHA-256 and ECDSA signatures
	if [ -n "$UPSTREAM_BASE_URL" ]; then
		upstream_url="${UPSTREAM_BASE_URL}/${series}/${arch}"
		local -A new_versions=()
		local new_apk new_base
		for new_apk in "${feed_dir}"/*.apk; do
			new_base="$(basename -- "$new_apk")"
			new_versions["${new_base%-r*.apk}"]="$new_base"
		done
		
		local upstream_sums="${TMP_DIR}/${series}-${arch}.SHA256SUMS" http_code
		http_code="$(curl -sSL --retry 3 --retry-delay 5 -w '%{http_code}' -o "$upstream_sums" "${upstream_url}/SHA256SUMS" || printf '000')"
		
		# Download, verify (SHA-256 + ECDSA), and retain prior APKs not superseded by newly built ones
		if [ "$http_code" = "200" ] && [ -s "$upstream_sums" ]; then
			log "Merging upstream packages from ${upstream_url}/SHA256SUMS"
			local expected_sha fname upstream_pv dl_tmp actual_sha
			while read -r expected_sha fname; do
				[ -n "$expected_sha" ] && [ -n "$fname" ] || continue
				fname="$(basename -- "${fname#\*}")"
				[[ "$fname" == *.apk ]] || continue
				if [ -f "${feed_dir}/${fname}" ]; then
					log "Overwriting upstream ${fname} with newly built copy"
					continue
				fi
				upstream_pv="${fname%-r*.apk}"
				if [ -n "${new_versions[$upstream_pv]:-}" ]; then
					log "Superseding upstream ${fname} with ${new_versions[$upstream_pv]}"
					continue
				fi
				dl_tmp="${TMP_DIR}/${fname}"
				if ! curl -fsSL --retry 3 --retry-delay 5 -R "${upstream_url}/${fname}" -o "$dl_tmp"; then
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
					log "WARNING: ECDSA verification failed for upstream ${fname}; skipping"
					rm -f "$dl_tmp"
					continue
				fi
				mv "$dl_tmp" "${feed_dir}/${fname}"
				log "Retained verified upstream package: ${fname}"
			done < "$upstream_sums"
		else
			log "No existing upstream feed at ${upstream_url}/SHA256SUMS (HTTP ${http_code}); indexing new packages only"
		fi
	fi

	local -a all_apks=("${feed_dir}"/*.apk)
	[ "${#all_apks[@]}" -gt 0 ] || die "No .apk files found in ${feed_dir}"

	# Retain only the newest KEEP_VERSIONS packages per package name
	if [ "$KEEP_VERSIONS" -gt 0 ]; then
		local -A seen=()
		local base pkg_name count
		while IFS= read -r base; do
			[ -n "$base" ] || continue
			# Extract base package name by stripping -<version>-r<release>.apk suffix
			if [[ "$base" =~ ^(.+)-[0-9][0-9A-Za-z._~+]*-r[0-9]+\.apk$ ]]; then
				pkg_name="${BASH_REMATCH[1]}"
			else
				pkg_name="${base%.apk}"
			fi
			# Increment per-package counter (newest first) and delete versions beyond KEEP_VERSIONS
			count=$(( ${seen[$pkg_name]:-0} + 1 ))
			seen["$pkg_name"]="$count"
			if [ "$count" -gt "$KEEP_VERSIONS" ]; then
				log "Pruning old package (${pkg_name}, >${KEEP_VERSIONS} retained): ${base}"
				rm -f "${feed_dir}/${base}"
			fi
		done < <(find "$feed_dir" -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort -V -r)
	fi

	# Rebuild packages.adb (signed and verified when keys exist) and regenerate SHA256SUMS
	local -a retained=("${feed_dir}"/*.apk)
	[ "${#retained[@]}" -gt 0 ] || die "No .apk files remaining in ${feed_dir} after pruning"

	log "Indexing ${#retained[@]} package(s) in ${series}/${arch}..."
	(
		cd "$feed_dir"
		rm -f packages.adb SHA256SUMS
		if [ -f "$SIGN_KEY" ]; then
			"$APK_BIN" mkndx --allow-untrusted --sign-key "$SIGN_KEY" --output packages.adb ./*.apk
			if [ -n "$KEYS_DIR" ]; then
				"$APK_BIN" verify --keys-dir "$KEYS_DIR" packages.adb ./*.apk
			fi
		else
			"$APK_BIN" mkndx --allow-untrusted --output packages.adb ./*.apk
		fi
		sha256sum ./*.apk packages.adb > SHA256SUMS
	)
}

# Escape HTML special characters (&, <, >, ") for safe template interpolation.
html_escape() {
	local s="$1"
	s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"; s="${s//\"/&quot;}"
	printf '%s' "$s"
}

# Wrap stdin HTML body in the shared document template and write to out_file.
render_page() {
	local out_file="$1" title
	title="$(html_escape "$2")"
	{
		cat <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>${title}</title>
  <style>
    body { font-family: system-ui, sans-serif; max-width: 860px; margin: 2rem auto; padding: 0 1rem; line-height: 1.5; }
    code { font-family: ui-monospace, monospace; }
    nav.breadcrumb { font-size: 0.9rem; color: #57606a; margin-bottom: 1rem; }
    nav.breadcrumb a { color: inherit; text-decoration: none; }
    nav.breadcrumb a:hover { text-decoration: underline; }
    ul { padding-left: 1.25rem; }
    li { margin: 0.35rem 0; }
    table { width: 100%; border-collapse: collapse; margin: 0.75rem 0 1.5rem; }
    th, td { text-align: left; padding: 0.5rem 0.75rem; border-bottom: 1px solid #d0d7de; }
    th { background: #f6f8fa; font-weight: 600; }
    td.num, th.num { text-align: right; white-space: nowrap; }
    td.date, th.date { white-space: nowrap; }
  </style>
</head>
<body>
HTML
		cat
		printf '</body>\n</html>\n'
	} > "$out_file"
}

# Render an unordered HTML list of directory links from arguments.
render_link_list() {
	local item item_esc
	printf '  <ul>\n'
	for item in "$@"; do
		item_esc="$(html_escape "$item")"
		printf '    <li><a href="%s/"><code>%s</code></a></li>\n' "$item_esc" "$item_esc"
	done
	printf '  </ul>\n'
}

# Generate Level 3 index: per-architecture package table with IEC sizes and UTC build dates.
generate_arch_page() {
	local series="$1" arch="$2"
	local arch_dir="${PUBLIC_DIR}/${series}/${arch}"
	local series_esc arch_esc apk_file apk_path apk_esc apk_size apk_date
	series_esc="$(html_escape "$series")"
	arch_esc="$(html_escape "$arch")"
	{
		cat <<HTML
  <nav class="breadcrumb"><a href="../../">Feed</a> / <a href="../"><code>${series_esc}</code></a> / <code>${arch_esc}</code></nav>
  <h1>OpenWrt ${series_esc} &mdash; <code>${arch_esc}</code></h1>
  <p><a href="packages.adb">packages.adb</a> | <a href="SHA256SUMS">SHA256SUMS</a> | <a href="../../public-key.pem">public-key.pem</a></p>
  <table>
    <thead><tr><th>Package</th><th class="num">Size</th><th class="date">Build Date (UTC)</th></tr></thead>
    <tbody>
HTML
		# Emit one HTML table row per .apk sorted newest-first with IEC size and UTC mtime
		while IFS= read -r apk_file; do
			[ -n "$apk_file" ] || continue
			apk_path="${arch_dir}/${apk_file}"
			apk_esc="$(html_escape "$apk_file")"
			apk_size="$(numfmt --to=iec-i --suffix=B "$(stat -c '%s' "$apk_path")")"
			apk_date="$(date -u -d "@$(stat -c '%Y' "$apk_path")" '+%Y-%m-%d %H:%M UTC')"
			printf '      <tr><td><a href="%s"><code>%s</code></a></td><td class="num">%s</td><td class="date">%s</td></tr>\n' \
				"$apk_esc" "$apk_esc" "$apk_size" "$apk_date"
		done < <(find "$arch_dir" -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort -V -r)
		printf '    </tbody>\n  </table>\n'
	} | render_page "${arch_dir}/index.html" "OpenWrt ${series} / ${arch} — APK v3 Package Feed"
}

# Entrypoint coordinating staging, per-arch merge/indexing, and 3-level HTML page generation.
main() {
	parse_args "$@"
	TMP_DIR="$(mktemp -d)"

	# Isolate public signing key in a temporary keys directory for apk verify
	if [ -f "$PUB_KEY" ]; then
		KEYS_DIR="${TMP_DIR}/keys"
		mkdir -p "$KEYS_DIR"
		cp -f "$PUB_KEY" "${KEYS_DIR}/public-key.pem"
	fi

	stage_artifacts

	# Discover OpenWrt major.minor series directories under public/
	local -a series_list=() arch_list=()
	mapfile -t series_list < <(
		find "$PUBLIC_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
			| grep -E '^[0-9]+\.[0-9]+$' | sort -V -r
	)
	[ "${#series_list[@]}" -gt 0 ] || die "No OpenWrt major.minor directories found in ${PUBLIC_DIR}"

	# Process each series/arch and render Level 3 (arch) and Level 2 (series) index pages
	local series arch series_esc
	for series in "${series_list[@]}"; do
		mapfile -t arch_list < <(
			find "${PUBLIC_DIR}/${series}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort
		)
		for arch in "${arch_list[@]}"; do
			merge_and_index_arch "$series" "$arch"
			generate_arch_page "$series" "$arch"
		done
		series_esc="$(html_escape "$series")"
		{
			printf '  <nav class="breadcrumb"><a href="../">Feed</a> / <code>%s</code></nav>\n' "$series_esc"
			printf '  <h1>OpenWrt %s APK v3 Package Feed</h1>\n' "$series_esc"
			printf '  <p>Public signing key: <a href="../public-key.pem">public-key.pem</a></p>\n'
			printf '  <h2>Target Architectures</h2>\n'
			render_link_list "${arch_list[@]}"
		} | render_page "${PUBLIC_DIR}/${series}/index.html" "OpenWrt ${series} — APK v3 Package Feed"
	done

	# Render Level 1 root index page listing all OpenWrt series
	{
		printf '  <h1>OpenWrt APK v3 Package Feed</h1>\n'
		printf '  <p>Public signing key: <a href="public-key.pem">public-key.pem</a></p>\n'
		printf '  <h2>OpenWrt Versions</h2>\n'
		render_link_list "${series_list[@]}"
	} | render_page "${PUBLIC_DIR}/index.html" "OpenWrt APK v3 Package Feed"

	log "Published feed ready under ${PUBLIC_DIR}"
}

main "$@"
