#!/usr/bin/env bash
# Generate a 3-level static HTML index for the GitHub Pages OpenWrt APK v3 feed.
# Produces index.html pages for OpenWrt versions, target architectures, and per-architecture package tables.
set -euo pipefail

# Default CLI configuration
PUBLIC_DIR=""

# Print CLI usage and options.
usage() {
	cat <<'EOF'
Generate a 3-level hierarchical static HTML index for the OpenWrt APK v3
GitHub Pages feed (versions -> architectures -> package list).

Usage:
  scripts/generate-pages.sh --public-dir <dir>

Options:
      --public-dir <dir>  Root directory of the assembled GitHub Pages site (required)
  -h, --help              Show this help message
EOF
}

# Print a prefixed informational message to stdout.
log() {
	printf '[generate-pages] %s\n' "$*"
}

# Print a prefixed error message to stderr and exit with status 1.
die() {
	printf '[generate-pages] ERROR: %s\n' "$*" >&2
	exit 1
}

# Escape HTML special characters (&, <, >, ") for safe template interpolation.
html_escape() {
	local s="$1"
	s="${s//&/&amp;}"
	s="${s//</&lt;}"
	s="${s//>/&gt;}"
	s="${s//\"/&quot;}"
	printf '%s' "$s"
}

# Wrap stdin HTML body with the shared document header/footer and write to out_file.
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
	log "Generated ${out_file}"
}

# Parse and validate CLI arguments.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			--public-dir) PUBLIC_DIR="${2:?missing value for $1}"; shift 2 ;;
			-h|--help)    usage; exit 0 ;;
			*)            die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	[ -n "$PUBLIC_DIR" ] || die "Missing required --public-dir"
	[ -d "$PUBLIC_DIR" ] || die "Public directory not found: $PUBLIC_DIR"
	PUBLIC_DIR="${PUBLIC_DIR%/}"
}

# Generate Level 3 index: detailed .apk package table for a single series and architecture.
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
    <thead>
      <tr>
        <th>Package</th>
        <th class="num">Size</th>
        <th class="date">Build Date (UTC)</th>
      </tr>
    </thead>
    <tbody>
HTML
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

# Generate Level 2 index: list of target architectures for a single OpenWrt series.
generate_series_page() {
	local series="$1"
	shift
	local -a arch_list=("$@")
	local series_esc arch arch_esc
	series_esc="$(html_escape "$series")"

	{
		cat <<HTML
  <nav class="breadcrumb"><a href="../">Feed</a> / <code>${series_esc}</code></nav>
  <h1>OpenWrt ${series_esc} APK v3 Package Feed</h1>
  <p>Public signing key: <a href="../public-key.pem">public-key.pem</a></p>
  <h2>Target Architectures</h2>
  <ul>
HTML
		for arch in "${arch_list[@]}"; do
			arch_esc="$(html_escape "$arch")"
			printf '    <li><a href="%s/"><code>%s</code></a></li>\n' "$arch_esc" "$arch_esc"
		done
		printf '  </ul>\n'
	} | render_page "${PUBLIC_DIR}/${series}/index.html" "OpenWrt ${series} — APK v3 Package Feed"
}

# Generate Level 1 index: top-level list of OpenWrt major.minor versions.
generate_root_page() {
	local -a series_list=("$@")
	local series series_esc

	{
		cat <<'HTML'
  <h1>OpenWrt APK v3 Package Feed</h1>
  <p>Public signing key: <a href="public-key.pem">public-key.pem</a></p>
  <h2>OpenWrt Versions</h2>
  <ul>
HTML
		for series in "${series_list[@]}"; do
			series_esc="$(html_escape "$series")"
			printf '    <li><a href="%s/"><code>%s</code></a></li>\n' "$series_esc" "$series_esc"
		done
		printf '  </ul>\n'
	} | render_page "${PUBLIC_DIR}/index.html" "OpenWrt APK v3 Package Feed"
}

# Entrypoint discovering OpenWrt series/arch directories and rendering all 3 HTML index levels.
main() {
	parse_args "$@"

	mapfile -t SERIES_LIST < <(
		find "$PUBLIC_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
			| grep -E '^[0-9]+\.[0-9]+$' | sort -V -r
	)
	[ "${#SERIES_LIST[@]}" -gt 0 ] || die "No OpenWrt major.minor directories found in ${PUBLIC_DIR}"

	local series arch
	local -a arch_list=()
	for series in "${SERIES_LIST[@]}"; do
		mapfile -t arch_list < <(
			find "${PUBLIC_DIR}/${series}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort
		)
		for arch in "${arch_list[@]}"; do
			generate_arch_page "$series" "$arch"
		done
		generate_series_page "$series" "${arch_list[@]}"
	done

	generate_root_page "${SERIES_LIST[@]}"
}

main "$@"
