#!/usr/bin/env bash
# Assemble, merge, verify, prune, sign, and generate HTML indexes for the GitHub Pages APK v3 feed.
set -euo pipefail
shopt -s nullglob

# Resolve repository paths and load shared helper functions
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
LOG_PREFIX="publish-feed"

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

# Default feed assembly and signing configuration
DIST_DIR="${REPO_ROOT}/dist"
PUBLIC_DIR=""
APK_BIN=""
UPSTREAM_BASE_URL=""
KEEP_VERSIONS="$DEFAULT_KEEP_VERSIONS"
SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
KEYS_DIR=""

# Print CLI usage and options.
usage() {
	cat <<EOF
Assemble newly built OpenWrt APK v3 packages into a GitHub Pages feed directory,
merge/verify previously published packages, prune old versions, rebuild signed
packages.adb + SHA256SUMS, and generate 3-level static HTML index pages.

Usage:
  scripts/publish-feed.sh --public-dir <dir> [options]

Options:
      --dist-dir <dir>           Built APK directory containing <series>/<arch>/*.apk (default: dist)
      --public-dir <dir>         Target GitHub Pages feed output directory (required)
      --apk-bin <path>           Path to OpenWrt 25.12+ host 'apk' v3 binary (auto-detected from .build/sdk)
      --upstream-base-url <url>  Existing live Pages base URL (e.g. https://user.github.io/repo)
      --keep-versions <N>        Max versions retained per package (default: ${DEFAULT_KEEP_VERSIONS}; 0 = keep all)
  -h, --help                     Show this help message
EOF
}

# Locate an executable host apk v3 binary from cached SDKs or PATH.
find_apk_bin() {
	local candidate
	for candidate in "${REPO_ROOT}"/.build/sdk/*/*/sdk/staging_dir/host/bin/apk; do
		if [ -x "$candidate" ]; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	command -v apk 2>/dev/null || return 1
}

# Parse and validate CLI arguments.
parse_args() {
	# Parse CLI flags
	while [ $# -gt 0 ]; do
		case "$1" in
			--dist-dir)          DIST_DIR="${2:?missing value for $1}"; shift 2 ;;
			--public-dir)        PUBLIC_DIR="${2:?missing value for $1}"; shift 2 ;;
			--apk-bin)           APK_BIN="${2:?missing value for $1}"; shift 2 ;;
			--upstream-base-url) UPSTREAM_BASE_URL="${2:?missing value for $1}"; shift 2 ;;
			--keep-versions)     KEEP_VERSIONS="${2:?missing value for $1}"; shift 2 ;;
			-h|--help)           usage; exit 0 ;;
			*)                   die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	# Validate and normalize output and dist directory paths
	[ -n "$PUBLIC_DIR" ] || die "--public-dir is required"
	mkdir -p "$PUBLIC_DIR"
	PUBLIC_DIR="$(realpath "$PUBLIC_DIR")"

	if [ -n "$DIST_DIR" ]; then
		[ -d "$DIST_DIR" ] || die "Dist directory not found: ${DIST_DIR}"
		DIST_DIR="$(realpath "$DIST_DIR")"
	fi

	# Resolve and verify the host apk v3 binary
	[ -n "$APK_BIN" ] || APK_BIN="$(find_apk_bin || true)"
	[ -n "$APK_BIN" ] && [ -x "$APK_BIN" ] || die "Executable host apk v3 binary not found (pass --apk-bin)"
	APK_BIN="$(realpath -s "$APK_BIN")"

	# Validate retention count and strip trailing slash from upstream URL
	case "$KEEP_VERSIONS" in
		''|*[!0-9]*) die "--keep-versions must be a non-negative integer (got: $KEEP_VERSIONS)" ;;
	esac
	UPSTREAM_BASE_URL="${UPSTREAM_BASE_URL%/}"
}

# List .apk filenames in a directory sorted by version descending.
list_apks_desc() {
	find "$1" -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort -V -r
}

# Copy newly built <series>/<arch>/*.apk files and public-key.pem into PUBLIC_DIR.
stage_artifacts() {
	local series_dir series arch_dir arch
	local -a apks=()

	# Copy built .apk artifacts organized by OpenWrt series and architecture
	for series_dir in "${DIST_DIR}"/*; do
		[ -d "$series_dir" ] || continue
		series="$(basename -- "$series_dir")"
		[[ "$series" =~ ^[0-9]+\.[0-9]+$ ]] || continue
		for arch_dir in "${series_dir}"/*; do
			[ -d "$arch_dir" ] || continue
			arch="$(basename -- "$arch_dir")"
			apks=("${arch_dir}"/*.apk)
			[ "${#apks[@]}" -gt 0 ] || continue
			mkdir -p "${PUBLIC_DIR}/${series}/${arch}"
			cp -pf "${apks[@]}" "${PUBLIC_DIR}/${series}/${arch}/"
		done
	done

	# Publish the feed's public signing key at the root
	[ -f "$PUB_KEY" ] && cp -f "$PUB_KEY" "${PUBLIC_DIR}/public-key.pem"
}

# Discover previously published <series>/<arch> directories from the live Pages feed so
# partial matrix builds or skipped cells do not drop existing feeds on Pages deployment.
discover_upstream_feeds() {
	[ -n "$UPSTREAM_BASE_URL" ] || return 0

	local root_html="${TMP_DIR}/upstream-root.html" http_code
	http_code="$(curl_http_code "${UPSTREAM_BASE_URL}/index.html" "$root_html")"
	if [ "$http_code" != "200" ] || [ ! -s "$root_html" ]; then
		return 0
	fi

	local -a upstream_series=() upstream_arches=()
	local series arch series_html sums_probe
	mapfile -t upstream_series < <(
		sed -nE 's|.*href="([0-9]+\.[0-9]+)/".*|\1|p' "$root_html" | sort -u
	)
	for series in "${upstream_series[@]}"; do
		[ -n "$series" ] || continue
		series_html="${TMP_DIR}/upstream-${series}.html"
		http_code="$(curl_http_code "${UPSTREAM_BASE_URL}/${series}/index.html" "$series_html")"
		[ "$http_code" = "200" ] && [ -s "$series_html" ] || continue

		mapfile -t upstream_arches < <(
			sed -nE 's|.*href="([A-Za-z0-9][A-Za-z0-9._+-]*)/".*|\1|p' "$series_html" | sort -u
		)
		for arch in "${upstream_arches[@]}"; do
			[ -n "$arch" ] || continue
			[ -d "${PUBLIC_DIR}/${series}/${arch}" ] && continue
			sums_probe="${TMP_DIR}/probe-${series}-${arch}.SHA256SUMS"
			http_code="$(curl_http_code "${UPSTREAM_BASE_URL}/${series}/${arch}/SHA256SUMS" "$sums_probe")"
			if [ "$http_code" = "200" ] && [ -s "$sums_probe" ]; then
				log "Preserving existing upstream feed: ${series}/${arch}"
				mkdir -p "${PUBLIC_DIR}/${series}/${arch}"
			fi
		done
	done
}

# Download an upstream .apk, verify its SHA-256 and ECDSA signature, and move it into feed_dir.
fetch_verified_upstream_apk() {
	local upstream_url="$1" fname="$2" expected_sha="$3" feed_dir="$4"
	local dl_tmp="${TMP_DIR}/${fname}" actual_sha=""

	# Download package preserving upstream modification timestamp
	if ! curl_fetch -R "${upstream_url}/${fname}" -o "$dl_tmp"; then
		log "WARNING: Failed to download upstream ${fname}; skipping"
		rm -f "$dl_tmp"
		return 1
	fi

	# Verify SHA-256 digest against upstream SHA256SUMS
	actual_sha="$(sha256sum "$dl_tmp" | awk '{print $1}')"
	if [ "$actual_sha" != "$expected_sha" ]; then
		log "WARNING: SHA-256 mismatch for upstream ${fname}; skipping"
		rm -f "$dl_tmp"
		return 1
	fi

	# Verify ECDSA signature when a public key directory is configured
	if [ -n "$KEYS_DIR" ] && ! "$APK_BIN" verify --keys-dir "$KEYS_DIR" "$dl_tmp" >/dev/null 2>&1; then
		log "WARNING: ECDSA verification failed for upstream ${fname}; skipping"
		rm -f "$dl_tmp"
		return 1
	fi

	mv "$dl_tmp" "${feed_dir}/${fname}"
}

# Fetch and retain previously published .apk packages not superseded by new builds.
merge_upstream_apks() {
	local series="$1" arch="$2"
	local feed_dir="${PUBLIC_DIR}/${series}/${arch}"
	[ -n "$UPSTREAM_BASE_URL" ] || return 0

	# Index newly built <pkg>-<version> stems to detect superseded upstream revisions
	local upstream_url="${UPSTREAM_BASE_URL}/${series}/${arch}"
	local -A new_versions=()
	local new_apk new_base
	for new_apk in "${feed_dir}"/*.apk; do
		new_base="$(basename -- "$new_apk")"
		new_versions["${new_base%-r*.apk}"]="$new_base"
	done

	# Fetch upstream SHA256SUMS manifest for this series/arch
	local upstream_sums="${TMP_DIR}/${series}-${arch}.SHA256SUMS" http_code
	http_code="$(curl_http_code "${upstream_url}/SHA256SUMS" "$upstream_sums")"
	if [ "$http_code" != "200" ] || [ ! -s "$upstream_sums" ]; then
		log "No existing upstream feed at ${upstream_url}/SHA256SUMS (HTTP ${http_code}); indexing new packages only"
		return 0
	fi

	# Download and verify each non-superseded upstream .apk listed in SHA256SUMS
	log "Merging upstream packages from ${upstream_url}/SHA256SUMS"
	local expected_sha fname upstream_pv
	while read -r expected_sha fname; do
		[ -n "$expected_sha" ] && [ -n "$fname" ] || continue
		fname="$(basename -- "${fname#\*}")"
		[[ "$fname" == *.apk ]] || continue
		# Skip upstream copy if an identical filename was just built
		if [ -f "${feed_dir}/${fname}" ]; then
			log "Overwriting upstream ${fname} with newly built copy"
			continue
		fi
		# Skip upstream revision superseded by a newly built copy of the same version
		upstream_pv="${fname%-r*.apk}"
		if [ -n "${new_versions[$upstream_pv]:-}" ]; then
			log "Superseding upstream ${fname} with ${new_versions[$upstream_pv]}"
			continue
		fi
		# Download, verify, and retain the upstream .apk
		if fetch_verified_upstream_apk "$upstream_url" "$fname" "$expected_sha" "$feed_dir"; then
			log "Retained verified upstream package: ${fname}"
		fi
	done < "$upstream_sums"
}

# Remove older .apk versions beyond KEEP_VERSIONS per package in a feed directory.
prune_old_apks() {
	local feed_dir="$1"
	local -a all_apks=("${feed_dir}"/*.apk)
	[ "${#all_apks[@]}" -gt 0 ] || die "No .apk files found in ${feed_dir}"
	[ "$KEEP_VERSIONS" -gt 0 ] || return 0

	# Walk packages newest-first and delete versions exceeding KEEP_VERSIONS per package name
	local -A seen=()
	local base pkg_name count
	while IFS= read -r base; do
		[ -n "$base" ] || continue
		# Extract package name from <pkg>-<version>-r<rel>.apk
		if [[ "$base" =~ ^(.+)-[0-9][0-9A-Za-z._~+]*-r[0-9]+\.apk$ ]]; then
			pkg_name="${BASH_REMATCH[1]}"
		else
			pkg_name="${base%.apk}"
		fi
		# Increment per-package counter and remove versions beyond KEEP_VERSIONS
		count=$(( ${seen[$pkg_name]:-0} + 1 ))
		seen["$pkg_name"]="$count"
		if [ "$count" -gt "$KEEP_VERSIONS" ]; then
			log "Pruning old package (${pkg_name}, >${KEEP_VERSIONS} retained): ${base}"
			rm -f "${feed_dir}/${base}"
		fi
	done < <(list_apks_desc "$feed_dir")
}

# Rebuild packages.adb, verify signatures, and write SHA256SUMS for a series/arch directory.
index_arch_dir() {
	local series="$1" arch="$2"
	local feed_dir="${PUBLIC_DIR}/${series}/${arch}"
	local -a retained=("${feed_dir}"/*.apk)
	[ "${#retained[@]}" -gt 0 ] || die "No .apk files remaining in ${feed_dir} after pruning"

	# Generate APK v3 index, verify signatures when signed, and record SHA-256 checksums
	log "Indexing ${#retained[@]} package(s) in ${series}/${arch}..."
	(
		cd "$feed_dir"
		rm -f packages.adb SHA256SUMS
		apk_mkndx "$APK_BIN" "$SIGN_KEY" packages.adb ./*.apk
		if [ -f "$SIGN_KEY" ] && [ -n "$KEYS_DIR" ]; then
			"$APK_BIN" verify --keys-dir "$KEYS_DIR" packages.adb ./*.apk
		fi
		sha256sum ./*.apk packages.adb > SHA256SUMS
	)
}

# Escape special HTML characters in a string.
html_escape() {
	local s="$1"
	s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"; s="${s//\"/&quot;}"
	printf '%s' "$s"
}

# Wrap stdin HTML content in the standard feed page layout and write to out_file.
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

# Render an HTML unordered list of subdirectory links.
render_link_list() {
	local item item_esc
	printf '  <ul>\n'
	for item in "$@"; do
		item_esc="$(html_escape "$item")"
		printf '    <li><a href="%s/"><code>%s</code></a></li>\n' "$item_esc" "$item_esc"
	done
	printf '  </ul>\n'
}

# Generate the architecture-level index.html listing all .apk packages with sizes and dates.
generate_arch_page() {
	local series="$1" arch="$2"
	local arch_dir="${PUBLIC_DIR}/${series}/${arch}"
	local series_esc arch_esc apk_file apk_esc bytes mtime apk_size apk_date
	series_esc="$(html_escape "$series")"
	arch_esc="$(html_escape "$arch")"

	# Emit page header and package table rows sorted newest-first
	{
		cat <<HTML
  <nav class="breadcrumb"><a href="../../">Feed</a> / <a href="../"><code>${series_esc}</code></a> / <code>${arch_esc}</code></nav>
  <h1>OpenWrt ${series_esc} &mdash; <code>${arch_esc}</code></h1>
  <p><a href="packages.adb">packages.adb</a> | <a href="SHA256SUMS">SHA256SUMS</a> | <a href="../../public-key.pem">public-key.pem</a></p>
  <table>
    <thead><tr><th>Package</th><th class="num">Size</th><th class="date">Build Date (UTC)</th></tr></thead>
    <tbody>
HTML
		while IFS= read -r apk_file; do
			[ -n "$apk_file" ] || continue
			apk_esc="$(html_escape "$apk_file")"
			read -r bytes mtime < <(stat -c '%s %Y' "${arch_dir}/${apk_file}")
			apk_size="$(numfmt --to=iec-i --suffix=B "$bytes")"
			apk_date="$(date -u -d "@${mtime}" '+%Y-%m-%d %H:%M UTC')"
			printf '      <tr><td><a href="%s"><code>%s</code></a></td><td class="num">%s</td><td class="date">%s</td></tr>\n' \
				"$apk_esc" "$apk_esc" "$apk_size" "$apk_date"
		done < <(list_apks_desc "$arch_dir")
		printf '    </tbody>\n  </table>\n'
	} | render_page "${arch_dir}/index.html" "OpenWrt ${series} / ${arch} — APK v3 Package Feed"
}

# Generate the OpenWrt series-level index.html listing target architectures.
generate_series_page() {
	local series="$1"
	shift
	local series_esc
	# Escape series name and render breadcrumb, heading, and architecture link list
	series_esc="$(html_escape "$series")"
	{
		printf '  <nav class="breadcrumb"><a href="../">Feed</a> / <code>%s</code></nav>\n' "$series_esc"
		printf '  <h1>OpenWrt %s APK v3 Package Feed</h1>\n' "$series_esc"
		printf '  <p>Public signing key: <a href="../public-key.pem">public-key.pem</a></p>\n'
		printf '  <h2>Target Architectures</h2>\n'
		render_link_list "$@"
	} | render_page "${PUBLIC_DIR}/${series}/index.html" "OpenWrt ${series} — APK v3 Package Feed"
}

# Generate the root feed index.html listing available OpenWrt series.
generate_root_page() {
	{
		printf '  <h1>OpenWrt APK v3 Package Feed</h1>\n'
		printf '  <p>Public signing key: <a href="public-key.pem">public-key.pem</a></p>\n'
		printf '  <h2>OpenWrt Versions</h2>\n'
		render_link_list "$@"
	} | render_page "${PUBLIC_DIR}/index.html" "OpenWrt APK v3 Package Feed"
}

# Entrypoint orchestrating artifact staging, upstream merging, pruning, indexing, and HTML generation.
main() {
	parse_args "$@"
	init_tmp_dir

	# Stage public signing key in a temporary keys directory for apk verify
	if [ -f "$PUB_KEY" ]; then
		KEYS_DIR="${TMP_DIR}/keys"
		mkdir -p "$KEYS_DIR"
		cp -f "$PUB_KEY" "${KEYS_DIR}/public-key.pem"
	fi

	# Copy newly built artifacts, preserve skipped upstream feeds, and discover series directories
	stage_artifacts
	discover_upstream_feeds

	local -a series_list=() arch_list=()
	mapfile -t series_list < <(
		find "$PUBLIC_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
			| grep -E '^[0-9]+\.[0-9]+$' | sort -V -r
	)
	[ "${#series_list[@]}" -gt 0 ] || die "No OpenWrt major.minor directories found in ${PUBLIC_DIR}"

	# Merge, prune, index, and generate HTML pages for each series and architecture
	local series arch
	for series in "${series_list[@]}"; do
		mapfile -t arch_list < <(
			find "${PUBLIC_DIR}/${series}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort
		)
		for arch in "${arch_list[@]}"; do
			merge_upstream_apks "$series" "$arch"
			prune_old_apks "${PUBLIC_DIR}/${series}/${arch}"
			index_arch_dir "$series" "$arch"
			generate_arch_page "$series" "$arch"
		done
		generate_series_page "$series" "${arch_list[@]}"
	done

	# Generate top-level feed index page
	generate_root_page "${series_list[@]}"
	log "Published feed ready under ${PUBLIC_DIR}"
}

main "$@"
