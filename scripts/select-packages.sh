#!/usr/bin/env bash
# Select packages and resolve target versions for a CI matrix cell (PR/push diff, daily schedule, or manual dispatch).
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
MATRIX_OPENWRT_VERSION="${MATRIX_OPENWRT_VERSION:-}"
MATRIX_CPU_ARCH="${MATRIX_CPU_ARCH:-}"
TARGET="${TARGET:-$DEFAULT_TARGET}"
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

# Entrypoint selecting packages, resolving versions, and emitting CI step outputs for one matrix cell.
main() {
	# Resolve CPU architecture, representative OpenWrt SDK target, and cache slug
	local arch target target_slug
	if [ -n "$MATRIX_CPU_ARCH" ]; then
		arch="$MATRIX_CPU_ARCH"
		target="$(arch_to_target "$arch")" \
			|| die "Unsupported CPU architecture '${arch}' (add mapping in scripts/common.sh:arch_to_target)"
	else
		target="$TARGET"
		arch="$(target_to_arch "$target")" \
			|| die "Unsupported target '${target}' (add mapping in scripts/common.sh:target_to_arch)"
	fi
	target_slug="${target//\//-}"

	# Resolve and validate OpenWrt release version and major.minor series
	local openwrt_version series sdk_cache_key
	openwrt_version="${MATRIX_OPENWRT_VERSION:-$DEFAULT_OPENWRT_VERSION}"
	openwrt_version="${openwrt_version//[[:space:]]/}"
	[[ "$openwrt_version" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]] \
		|| die "Invalid OpenWrt version '${openwrt_version}' (expected e.g. ${DEFAULT_OPENWRT_VERSION})"
	series="${BASH_REMATCH[1]}"
	sdk_cache_key="${openwrt_version}-${target_slug}"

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

	# Select candidate packages from non-Markdown git diff (PR/push) or full feed (schedule/dispatch)
	local -a candidates=()
	if [ "$EVENT_NAME" = "pull_request" ] || [ "$EVENT_NAME" = "push" ]; then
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
	local -A resolved=()
	local pkg mk ver
	for pkg in "${candidates[@]}"; do
		[ -n "${pkg_path[$pkg]:-}" ] || die "Unknown package '${pkg}'"
		mk="${REPO_ROOT}/${pkg_path[$pkg]}/Makefile"
		ver="$(resolve_package_version "$pkg" "$mk")"
		resolved["$pkg"]="$ver"
		log "Resolved ${pkg} version: ${ver}"
	done

	# On scheduled runs, skip packages already present in this series/arch live feed
	local -a build_pkgs=("${candidates[@]}")
	if [ "$EVENT_NAME" = "schedule" ] && [ -n "$PAGES_BASE_URL" ] && [ "${#candidates[@]}" -gt 0 ]; then
		local base_url="${PAGES_BASE_URL%/}" feed_url sums_path http_code
		feed_url="${base_url}/${series}/${arch}"
		init_tmp_dir
		sums_path="${TMP_DIR}/${series}-${arch}.SHA256SUMS"
		http_code="$(curl_http_code "${feed_url}/SHA256SUMS" "$sums_path")"
		if [ "$http_code" != "200" ] || [ ! -s "$sums_path" ]; then
			log "No live feed index at ${feed_url}/SHA256SUMS (HTTP ${http_code}); full build required."
		else
			build_pkgs=()
			local apk_name
			# Check each candidate .apk against SHA256SUMS and live HTTP HEAD
			for pkg in "${candidates[@]}"; do
				apk_name="${pkg}-${resolved[$pkg]}-r1.apk"
				if awk -v f="$apk_name" '{ n=$2; sub(/^\*/, "", n); sub(/^\.\//, "", n); if (n == f) ok=1 } END { exit !ok }' "$sums_path" \
					&& curl_fetch -I "${feed_url}/${apk_name}" >/dev/null 2>&1; then
					log "Already published (${series}/${arch}): ${apk_name}"
				else
					log "Missing in live feed: ${feed_url}/${apk_name}"
					build_pkgs+=("$pkg")
				fi
			done
		fi
	fi

	# Emit compact outputs for downstream steps in this matrix job
	local should_build="true" pkgs_csv="" pkg_vers_csv=""
	if [ "${#build_pkgs[@]}" -eq 0 ]; then
		should_build="false"
		if [ "$EVENT_NAME" = "schedule" ]; then
			log "All target packages are already up to date in ${series}/${arch}; skipping build."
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
		log "Packages to build (${openwrt_version} / ${arch}): ${pkgs_csv} (${pkg_vers_csv})"
	fi

	write_output "should_build" "$should_build"
	write_output "packages" "$pkgs_csv"
	write_output "package_versions" "$pkg_vers_csv"
	write_output "openwrt_version" "$openwrt_version"
	write_output "openwrt_series" "$series"
	write_output "cpu_arch" "$arch"
	write_output "sdk_cache_key" "$sdk_cache_key"
}

main "$@"
