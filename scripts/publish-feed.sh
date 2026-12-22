#!/usr/bin/env bash
# Assemble, merge, verify, prune, sign, and generate HTML indexes for the GitHub Pages APK v3 feed.
set -euo pipefail
shopt -s nullglob

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
LOG_PREFIX="publish-feed"

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

DIST_DIR="${REPO_ROOT}/dist"
PUBLIC_DIR=""
APK_BIN=""
UPSTREAM_BASE_URL=""
KEEP_VERSIONS="$DEFAULT_KEEP_VERSIONS"
SIGN_KEY="${REPO_ROOT}/keys/private-key.pem"
PUB_KEY="${REPO_ROOT}/keys/public-key.pem"
KEYS_DIR=""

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

parse_args() {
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

	[ -n "$PUBLIC_DIR" ] || die "--public-dir is required"
	mkdir -p "$PUBLIC_DIR"
	PUBLIC_DIR="$(realpath "$PUBLIC_DIR")"

	if [ -n "$DIST_DIR" ]; then
		[ -d "$DIST_DIR" ] || die "Dist directory not found: ${DIST_DIR}"
		DIST_DIR="$(realpath "$DIST_DIR")"
	fi

	[ -n "$APK_BIN" ] || APK_BIN="$(find_apk_bin || true)"
	[ -n "$APK_BIN" ] && [ -x "$APK_BIN" ] || die "Executable host apk v3 binary not found (pass --apk-bin)"
	APK_BIN="$(realpath -s "$APK_BIN")"

	case "$KEEP_VERSIONS" in
		''|*[!0-9]*) die "--keep-versions must be a non-negative integer (got: $KEEP_VERSIONS)" ;;
	esac
	UPSTREAM_BASE_URL="${UPSTREAM_BASE_URL%/}"
}

list_apks_desc() {
	find "$1" -maxdepth 1 -type f -name '*.apk' -printf '%f\n' | sort -V -r
}

stage_artifacts() {
	local series_dir series arch_dir arch
	local -a apks=()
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

	[ -f "$PUB_KEY" ] && cp -f "$PUB_KEY" "${PUBLIC_DIR}/public-key.pem"
}

fetch_verified_upstream_apk() {
	local upstream_url="$1" fname="$2" expected_sha="$3" feed_dir="$4"
	local dl_tmp="${TMP_DIR}/${fname}" actual_sha=""

	if ! curl_fetch -R "${upstream_url}/${fname}" -o "$dl_tmp"; then
		log "WARNING: Failed to download upstream ${fname}; skipping"
		rm -f "$dl_tmp"
		return 1
	fi
	actual_sha="$(sha256sum "$dl_tmp" | awk '{print $1}')"
	if [ "$actual_sha" != "$expected_sha" ]; then
		log "WARNING: SHA-256 mismatch for upstream ${fname}; skipping"
		rm -f "$dl_tmp"
		return 1
	fi
	if [ -n "$KEYS_DIR" ] && ! "$APK_BIN" verify --keys-dir "$KEYS_DIR" "$dl_tmp" >/dev/null 2>&1; then
		log "WARNING: ECDSA verification failed for upstream ${fname}; skipping"
		rm -f "$dl_tmp"
		return 1
	fi

	mv "$dl_tmp" "${feed_dir}/${fname}"
}

merge_upstream_apks() {
	local series="$1" arch="$2"
	local feed_dir="${PUBLIC_DIR}/${series}/${arch}"
	[ -n "$UPSTREAM_BASE_URL" ] || return 0

	local upstream_url="${UPSTREAM_BASE_URL}/${series}/${arch}"
	local -A new_versions=()
	local new_apk new_base
	for new_apk in "${feed_dir}"/*.apk; do
		new_base="$(basename -- "$new_apk")"
		new_versions["${new_base%-r*.apk}"]="$new_base"
	done

	local upstream_sums="${TMP_DIR}/${series}-${arch}.SHA256SUMS" http_code
	http_code="$(curl_http_code "${upstream_url}/SHA256SUMS" "$upstream_sums")"
	if [ "$http_code" != "200" ] || [ ! -s "$upstream_sums" ]; then
		log "No existing upstream feed at ${upstream_url}/SHA256SUMS (HTTP ${http_code}); indexing new packages only"
		return 0
	fi

	log "Merging upstream packages from ${upstream_url}/SHA256SUMS"
	local expected_sha fname upstream_pv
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
		if fetch_verified_upstream_apk "$upstream_url" "$fname" "$expected_sha" "$feed_dir"; then
			log "Retained verified upstream package: ${fname}"
		fi
	done < "$upstream_sums"
}

prune_old_apks() {
	local feed_dir="$1"
	local -a all_apks=("${feed_dir}"/*.apk)
	[ "${#all_apks[@]}" -gt 0 ] || die "No .apk files found in ${feed_dir}"
	[ "$KEEP_VERSIONS" -gt 0 ] || return 0

	local -A seen=()
	local base pkg_name count
	while IFS= read -r base; do
		[ -n "$base" ] || continue
		if [[ "$base" =~ ^(.+)-[0-9][0-9A-Za-z._~+]*-r[0-9]+\.apk$ ]]; then
			pkg_name="${BASH_REMATCH[1]}"
		else
			pkg_name="${base%.apk}"
		fi
		count=$(( ${seen[$pkg_name]:-0} + 1 ))
		seen["$pkg_name"]="$count"
		if [ "$count" -gt "$KEEP_VERSIONS" ]; then
			log "Pruning old package (${pkg_name}, >${KEEP_VERSIONS} retained): ${base}"
			rm -f "${feed_dir}/${base}"
		fi
	done < <(list_apks_desc "$feed_dir")
}

index_arch_dir() {
	local series="$1" arch="$2"
	local feed_dir="${PUBLIC_DIR}/${series}/${arch}"
	local -a retained=("${feed_dir}"/*.apk)
	[ "${#retained[@]}" -gt 0 ] || die "No .apk files remaining in ${feed_dir} after pruning"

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

html_escape() {
	local s="$1"
	s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"; s="${s//\"/&quot;}"
	printf '%s' "$s"
}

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

render_link_list() {
	local item item_esc
	printf '  <ul>\n'
	for item in "$@"; do
		item_esc="$(html_escape "$item")"
		printf '    <li><a href="%s/"><code>%s</code></a></li>\n' "$item_esc" "$item_esc"
	done
	printf '  </ul>\n'
}

generate_arch_page() {
	local series="$1" arch="$2"
	local arch_dir="${PUBLIC_DIR}/${series}/${arch}"
	local series_esc arch_esc apk_file apk_esc bytes mtime apk_size apk_date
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

generate_series_page() {
	local series="$1"
	shift
	local series_esc
	series_esc="$(html_escape "$series")"
	{
		printf '  <nav class="breadcrumb"><a href="../">Feed</a> / <code>%s</code></nav>\n' "$series_esc"
		printf '  <h1>OpenWrt %s APK v3 Package Feed</h1>\n' "$series_esc"
		printf '  <p>Public signing key: <a href="../public-key.pem">public-key.pem</a></p>\n'
		printf '  <h2>Target Architectures</h2>\n'
		render_link_list "$@"
	} | render_page "${PUBLIC_DIR}/${series}/index.html" "OpenWrt ${series} — APK v3 Package Feed"
}

generate_root_page() {
	{
		printf '  <h1>OpenWrt APK v3 Package Feed</h1>\n'
		printf '  <p>Public signing key: <a href="public-key.pem">public-key.pem</a></p>\n'
		printf '  <h2>OpenWrt Versions</h2>\n'
		render_link_list "$@"
	} | render_page "${PUBLIC_DIR}/index.html" "OpenWrt APK v3 Package Feed"
}

main() {
	parse_args "$@"
	init_tmp_dir

	if [ -f "$PUB_KEY" ]; then
		KEYS_DIR="${TMP_DIR}/keys"
		mkdir -p "$KEYS_DIR"
		cp -f "$PUB_KEY" "${KEYS_DIR}/public-key.pem"
	fi

	stage_artifacts

	local -a series_list=() arch_list=()
	mapfile -t series_list < <(
		find "$PUBLIC_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
			| grep -E '^[0-9]+\.[0-9]+$' | sort -V -r
	)
	[ "${#series_list[@]}" -gt 0 ] || die "No OpenWrt major.minor directories found in ${PUBLIC_DIR}"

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

	generate_root_page "${series_list[@]}"
	log "Published feed ready under ${PUBLIC_DIR}"
}

main "$@"
