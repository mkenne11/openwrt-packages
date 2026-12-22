#!/usr/bin/env bash
# Select packages and resolve target versions for CI builds (PR/push diff, daily schedule, or dispatch).
set -euo pipefail

# Resolve repository paths and load shared helper functions
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
LOG_PREFIX="select-packages"

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

# CI workflow environment inputs and defaults
EVENT_NAME="${EVENT_NAME:-}"
BASE_SHA="${BASE_SHA:-}"
TARGET="${TARGET:-$DEFAULT_TARGET}"
INPUT_OPENWRT_VERSION="${INPUT_OPENWRT_VERSION:-$DEFAULT_OPENWRT_VERSION}"
INPUT_PACKAGES="${INPUT_PACKAGES:-all}"
INPUT_PACKAGE_VERSIONS="${INPUT_PACKAGE_VERSIONS:-}"
PAGES_BASE_URL="${PAGES_BASE_URL:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"

# Append a key=value output to GITHUB_OUTPUT (or stdout when running locally).
write_output() {
	if [ -n "$GITHUB_OUTPUT" ]; then
		printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
	else
		printf '%s=%s\n' "$1" "$2"
	fi
}

# Join positional arguments into a comma-separated string.
join_csv() {
	local IFS=','
	printf '%s\n' "$*"
}

# Entrypoint selecting packages, resolving versions, and emitting CI step outputs.
main() {
	# Validate target and derive architecture and cache slug
	local arch target_slug
	arch="$(target_to_arch "$TARGET")" \
		|| die "Unsupported target '${TARGET}' (expected mediatek/filogic or mediatek/mt7622)"
	target_slug="${TARGET//\//-}"

	# Validate and deduplicate OpenWrt release version(s) and major.minor series
	local -a raw_versions=() versions=() series_list=()
	local v series
	IFS=',' read -r -a raw_versions <<< "$INPUT_OPENWRT_VERSION"
	for v in "${raw_versions[@]}"; do
		v="${v//[[:space:]]/}"
		[ -n "$v" ] || continue
		[[ "$v" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]] \
			|| die "Invalid OpenWrt version '${v}' (expected e.g. ${DEFAULT_OPENWRT_VERSION})"
		series="${BASH_REMATCH[1]}"
		[[ " ${versions[*]} " == *" ${v} "* ]] || versions+=("$v")
		[[ " ${series_list[*]} " == *" ${series} "* ]] || series_list+=("$series")
	done
	[ "${#versions[@]}" -gt 0 ] || die "At least one OpenWrt release version is required"

	# Discover all feed packages and index name <-> relative path
	local -a all_paths=() all_pkgs=()
	local -A pkg_path=() pkg_by_path=()
	local p name
	mapfile -t all_paths < <(discover_packages "$REPO_ROOT")
	for p in "${all_paths[@]}"; do
		[ -n "$p" ] || continue
		name="$(basename "$p")"
		pkg_path["$name"]="$p"
		pkg_by_path["$p"]="$name"
		all_pkgs+=("$name")
	done
	[ "${#all_pkgs[@]}" -gt 0 ] || die "No feed packages discovered"

	# Select candidate packages from dispatch input, non-Markdown git diff, or full feed
	local -a candidates=()
	# Use explicit comma-separated packages from manual workflow_dispatch input
	if [ "$EVENT_NAME" = "workflow_dispatch" ] && [ -n "$INPUT_PACKAGES" ] && [ "$INPUT_PACKAGES" != "all" ]; then
		local -a req_list=()
		local req
		IFS=',' read -r -a req_list <<< "$INPUT_PACKAGES"
		for req in "${req_list[@]}"; do
			req="${req//[[:space:]]/}"
			[ -n "$req" ] && candidates+=("$req")
		done
	# On PR/push, select packages touched by non-Markdown changes (or all if build infra changed)
	elif [ "$EVENT_NAME" = "pull_request" ] || [ "$EVENT_NAME" = "push" ]; then
		if [ -z "$BASE_SHA" ] || [[ "$BASE_SHA" =~ ^0+$ ]] \
			|| ! git -C "$REPO_ROOT" cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
			log "Base commit unavailable; selecting all feed packages."
			candidates=("${all_pkgs[@]}")
		else
			local -a changed_files=()
			local -A touched=()
			local f rest cat_dir pkg_dir build_all=0
			mapfile -t changed_files < <(git -C "$REPO_ROOT" diff --name-only "${BASE_SHA}...HEAD" -- ':!*.md')
			for f in "${changed_files[@]}"; do
				case "$f" in
					scripts/*|.github/workflows/*|keys/*) build_all=1; break ;;
					Makefile) [ "$EVENT_NAME" = "pull_request" ] && { build_all=1; break; } ;;
					packages/*/*/*)
						rest="${f#packages/}"
						cat_dir="${rest%%/*}"
						rest="${rest#*/}"
						pkg_dir="packages/${cat_dir}/${rest%%/*}"
						[ -n "${pkg_by_path[$pkg_dir]:-}" ] && touched["${pkg_by_path[$pkg_dir]}"]=1
						;;
				esac
			done
			if [ "$build_all" -eq 1 ]; then
				candidates=("${all_pkgs[@]}")
			else
				for name in "${all_pkgs[@]}"; do
					[ -n "${touched[$name]:-}" ] && candidates+=("$name")
				done
			fi
		fi
	else
		candidates=("${all_pkgs[@]}")
	fi

	# Resolve target versions for all candidate packages
	local -A overrides=() resolved=()
	[ -n "$INPUT_PACKAGE_VERSIONS" ] && parse_version_overrides "$INPUT_PACKAGE_VERSIONS" overrides
	local pkg mk ver
	for pkg in "${candidates[@]}"; do
		[ -n "${pkg_path[$pkg]:-}" ] || die "Unknown package '${pkg}'"
		mk="${REPO_ROOT}/${pkg_path[$pkg]}/Makefile"
		ver="$(resolve_package_version "$pkg" "$mk" "${overrides[$pkg]:-}")"
		resolved["$pkg"]="$ver"
		log "Resolved ${pkg} version: ${ver}"
	done

	# On scheduled runs, skip packages already present in every live series/arch feed
	local -a build_pkgs=("${candidates[@]}")
	if [ "$EVENT_NAME" = "schedule" ] && [ -n "$PAGES_BASE_URL" ] && [ "${#candidates[@]}" -gt 0 ]; then
		local base_url="${PAGES_BASE_URL%/}" sums_path http_code all_sums_ok=1
		local -A sums_files=()
		init_tmp_dir
		# Fetch live SHA256SUMS for every target series
		for series in "${series_list[@]}"; do
			sums_path="${TMP_DIR}/${series}-${arch}.SHA256SUMS"
			http_code="$(curl_http_code "${base_url}/${series}/${arch}/SHA256SUMS" "$sums_path")"
			if [ "$http_code" != "200" ] || [ ! -s "$sums_path" ]; then
				log "No live feed index at ${base_url}/${series}/${arch}/SHA256SUMS (HTTP ${http_code}); full build required."
				all_sums_ok=0
				break
			fi
			sums_files["$series"]="$sums_path"
		done

		# Keep only packages missing from any target series' live feed
		if [ "$all_sums_ok" -eq 1 ]; then
			build_pkgs=()
			local apk_name published feed_url
			# Check each candidate .apk against every series' SHA256SUMS and live HTTP HEAD
			for pkg in "${candidates[@]}"; do
				apk_name="${pkg}-${resolved[$pkg]}-r1.apk"
				published=1
				for series in "${series_list[@]}"; do
					feed_url="${base_url}/${series}/${arch}"
					if ! awk -v f="$apk_name" '{ n=$2; sub(/^\*/, "", n); sub(/^\.\//, "", n); if (n == f) ok=1 } END { exit !ok }' "${sums_files[$series]}" \
						|| ! curl_fetch -I "${feed_url}/${apk_name}" >/dev/null 2>&1; then
						log "Missing in live feed: ${feed_url}/${apk_name}"
						published=0
						break
					fi
				done
				if [ "$published" -eq 1 ]; then
					log "Already published: ${apk_name}"
				else
					build_pkgs+=("$pkg")
				fi
			done
		fi
	fi

	# Emit compact outputs for downstream steps in the same job
	local versions_csv sdk_cache_key should_build="true" pkgs_csv="" pkg_vers_csv=""
	versions_csv="$(join_csv "${versions[@]}")"
	sdk_cache_key="${versions_csv//,/-}-${target_slug}"

	# Set should_build=false if nothing to build; otherwise format CSV package and version lists
	if [ "${#build_pkgs[@]}" -eq 0 ]; then
		should_build="false"
		if [ "$EVENT_NAME" = "schedule" ]; then
			log "All target packages are already up to date in GitHub Pages feed; skipping build."
		else
			log "No non-Markdown package or build changes detected; skipping build."
		fi
	else
		pkgs_csv="$(join_csv "${build_pkgs[@]}")"
		local -a ver_pairs=()
		for pkg in "${build_pkgs[@]}"; do
			ver_pairs+=("${pkg}=${resolved[$pkg]}")
		done
		pkg_vers_csv="$(join_csv "${ver_pairs[@]}")"
		log "Packages to build: ${pkgs_csv} (${pkg_vers_csv})"
	fi

	write_output "should_build" "$should_build"
	write_output "packages" "$pkgs_csv"
	write_output "package_versions" "$pkg_vers_csv"
	write_output "openwrt_versions" "$versions_csv"
	write_output "sdk_cache_key" "$sdk_cache_key"
}

main "$@"
