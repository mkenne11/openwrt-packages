#!/usr/bin/env bash
# Resolve OpenWrt release versions, deduplicated targets, candidate packages,
# and target versions for the build-publish-packages GitHub Actions workflow.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
CI_ANNOTATIONS=1

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

# Workflow/event environment inputs
EVENT_NAME="${EVENT_NAME:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"
KEEP_VERSIONS="${INPUT_KEEP_VERSIONS:-5}"
VERSION_MODE="${INPUT_VERSION_MODE:-latest}"

# Resolved matrix state populated across pipeline stages
VERSIONS_ARRAY=()
SERIES_ARRAY=()
VERSIONS_JSON=""
DEDUP_TARGETS=()
ARCHS=()
TARGETS_JSON=""
ALL_PKGS=()
CANDIDATE_PKGS=()
BUILD_PKGS=()
declare -A PKG_PATH=()
declare -A PKG_BY_PATH=()
declare -A OVERRIDES=()
declare -A RESOLVED_VER=()
declare -A SUMS_FILES=()

# Write a key=value output to GITHUB_OUTPUT (or stdout for local runs).
write_output() {
	if [ -n "$GITHUB_OUTPUT" ]; then
		printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
	else
		printf '%s=%s\n' "$1" "$2"
	fi
}

# Serialize positional arguments as a compact JSON string array.
to_json_array() {
	local out="[" item sep=""
	for item in "$@"; do
		out+="${sep}\"${item}\""
		sep=","
	done
	printf '%s]\n' "$out"
}

# Join positional arguments with commas.
join_csv() {
	local IFS=','
	printf '%s\n' "$*"
}

# Resolve, expand, validate, and deduplicate target OpenWrt release versions and series.
resolve_openwrt_versions() {
	local -a default_versions=() raw_versions=()
	mapfile -t default_versions < <(printf '%s\n' "${OPENWRT_VERSIONS:-}" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || true)

	# Choose candidate OpenWrt versions from manual input, release branch, or workflow defaults
	local v raw ver series branch_ver
	if [ -n "${INPUT_VERSIONS:-}" ]; then
		mapfile -t raw_versions < <(printf '%s\n' "$INPUT_VERSIONS" | tr ',[]"' '\n' | awk 'NF')
	elif [[ "${GITHUB_REF_NAME:-}" == openwrt-* ]]; then
		branch_ver="${GITHUB_REF_NAME#openwrt-}"
		for v in "${default_versions[@]}"; do
			if [ "$v" = "$branch_ver" ] || [[ "$v" == "${branch_ver}."* ]]; then
				raw_versions+=("$v")
			fi
		done
		[ "${#raw_versions[@]}" -gt 0 ] || raw_versions=("$branch_ver")
	else
		raw_versions=("${default_versions[@]}")
	fi

	[ "${#raw_versions[@]}" -gt 0 ] || die "OPENWRT_VERSIONS must contain at least one OpenWrt version"

	# Validate versions, expand major.minor series to full releases, and deduplicate
	for raw in "${raw_versions[@]}"; do
		if [[ "$raw" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
			ver="$raw"
			series="${BASH_REMATCH[1]}"
		elif [[ "$raw" =~ ^([0-9]+\.[0-9]+)$ ]]; then
			series="${BASH_REMATCH[1]}"
			ver=""
			for v in "${default_versions[@]}"; do
				if [[ "$v" == "${series}."* ]]; then
					ver="$v"
					break
				fi
			done
			[ -n "$ver" ] || die "OpenWrt series '${raw}' requires a full release version (e.g. ${raw}.6) for native SDK download"
		else
			die "Invalid OpenWrt version '${raw}' (expected e.g. 25.12.6)"
		fi
		[[ " ${VERSIONS_ARRAY[*]} " == *" ${ver} "* ]] || VERSIONS_ARRAY+=("$ver")
		[[ " ${SERIES_ARRAY[*]} " == *" ${series} "* ]] || SERIES_ARRAY+=("$series")
	done

	VERSIONS_JSON="$(to_json_array "${VERSIONS_ARRAY[@]}")"
	log "Resolved OpenWrt versions: ${VERSIONS_JSON} (series: ${SERIES_ARRAY[*]})"
}

# Parse requested targets and deduplicate targets sharing the same OpenWrt package architecture.
resolve_targets() {
	local raw_targets="${INPUT_TARGETS:-[\"mediatek/filogic\"]}"
	local target arch
	local -A seen_arch_target=()

	# Parse requested targets and keep only the first target per shared architecture
	while IFS= read -r target; do
		target="$(printf '%s' "$target" | tr -d '[:space:]')"
		[ -n "$target" ] || continue
		arch="$(target_to_arch "$target" || true)"

		if [ -n "$arch" ]; then
			if [ -n "${seen_arch_target[$arch]:-}" ]; then
				printf '::notice::Skipping duplicate %s target '\''%s'\'' (already covered by '\''%s'\'').\n' \
					"$arch" "$target" "${seen_arch_target[$arch]}"
				continue
			fi
			seen_arch_target["$arch"]="$target"
			ARCHS+=("$arch")
			log "Selected SDK target '${target}' for architecture '${arch}'."
		fi
		DEDUP_TARGETS+=("$target")
	done < <(printf '%s\n' "$raw_targets" | tr -d '[]"' | tr ',' '\n')

	[ "${#DEDUP_TARGETS[@]}" -gt 0 ] || die "No valid OpenWrt targets resolved from '${raw_targets}'"

	# Serialize deduplicated targets as a JSON array for the CI matrix
	TARGETS_JSON="$(to_json_array "${DEDUP_TARGETS[@]}")"
	log "Resolved deduplicated build targets: ${TARGETS_JSON} (architectures: ${ARCHS[*]:-unknown})"
}

# Discover all feed packages and build bidirectional name <-> path indexes.
discover_feed_packages() {
	local -a all_paths=()
	local p name
	# Populate package name <-> relative path lookup maps
	mapfile -t all_paths < <(discover_packages "$REPO_ROOT")
	for p in "${all_paths[@]}"; do
		[ -n "$p" ] || continue
		name="$(basename "$p")"
		PKG_PATH["$name"]="$p"
		PKG_BY_PATH["$p"]="$name"
		ALL_PKGS+=("$name")
	done
	[ "${#ALL_PKGS[@]}" -gt 0 ] || die "No feed packages discovered"
}

# Select candidate packages based on trigger event and non-Markdown git diff.
select_candidate_packages() {
	# Honor explicit package list on manual workflow_dispatch runs
	if [ "$EVENT_NAME" = "workflow_dispatch" ] && [ -n "${INPUT_PACKAGES:-}" ] && [ "$INPUT_PACKAGES" != "all" ]; then
		local -a requested=()
		local req
		IFS=',' read -r -a requested <<< "$INPUT_PACKAGES"
		for req in "${requested[@]}"; do
			if [ -n "$req" ]; then
				CANDIDATE_PKGS+=("$req")
			fi
		done
		return 0
	fi

	# Select all packages for scheduled or other non-diff events
	if [ "$EVENT_NAME" != "pull_request" ] && [ "$EVENT_NAME" != "push" ]; then
		CANDIDATE_PKGS=("${ALL_PKGS[@]}")
		return 0
	fi

	# Determine base commit SHA for pull_request or push diff
	local base_sha=""
	if [ "$EVENT_NAME" = "pull_request" ]; then
		base_sha="${PR_BASE_SHA:-}"
	elif [ -n "${PUSH_BEFORE_SHA:-}" ] && [[ ! "$PUSH_BEFORE_SHA" =~ ^0+$ ]]; then
		base_sha="$PUSH_BEFORE_SHA"
	fi

	# Fall back to building all packages if base commit is unavailable
	if [ -z "$base_sha" ] || ! git -C "$REPO_ROOT" cat-file -e "${base_sha}^{commit}" 2>/dev/null; then
		log "Base commit unavailable; selecting all feed packages."
		CANDIDATE_PKGS=("${ALL_PKGS[@]}")
		return 0
	fi

	# List non-Markdown files changed since base_sha
	local -a changed_files=()
	mapfile -t changed_files < <(git -C "$REPO_ROOT" diff --name-only "${base_sha}...HEAD" -- ':!*.md')

	# Trigger full build on shared infra changes; otherwise mark only touched packages
	local -A touched=()
	local f rest cat_dir pkg_dir name
	for f in "${changed_files[@]}"; do
		case "$f" in
			scripts/*|.github/workflows/*|keys/*)
				CANDIDATE_PKGS=("${ALL_PKGS[@]}")
				return 0
				;;
			Makefile)
				# Compile-test all packages on PR Makefile edits without forcing full redeploy on push
				if [ "$EVENT_NAME" = "pull_request" ]; then
					CANDIDATE_PKGS=("${ALL_PKGS[@]}")
					return 0
				fi
				;;
			packages/*/*/*)
				rest="${f#packages/}"
				cat_dir="${rest%%/*}"
				rest="${rest#*/}"
				pkg_dir="packages/${cat_dir}/${rest%%/*}"
				if [ -n "${PKG_BY_PATH[$pkg_dir]:-}" ]; then
					touched["${PKG_BY_PATH[$pkg_dir]}"]=1
				fi
				;;
		esac
	done

	# Collect touched packages in deterministic sorted order
	for name in "${ALL_PKGS[@]}"; do
		if [ -n "${touched[$name]:-}" ]; then
			CANDIDATE_PKGS+=("$name")
		fi
	done
}

# Resolve target version for each candidate package from overrides, GitHub releases, or pinned Makefile.
resolve_package_versions() {
	if [ -n "${INPUT_PACKAGE_VERSIONS:-}" ]; then
		parse_version_overrides "$INPUT_PACKAGE_VERSIONS" OVERRIDES
	fi

	# Validate each candidate package and resolve its target version
	local pkg mk ver
	for pkg in "${CANDIDATE_PKGS[@]}"; do
		[ -n "${PKG_PATH[$pkg]:-}" ] || die "Unknown package '${pkg}'"
		mk="${REPO_ROOT}/${PKG_PATH[$pkg]}/Makefile"
		ver="$(resolve_package_version "$pkg" "$mk" "$VERSION_MODE" "${OVERRIDES[$pkg]:-}")"
		RESOLVED_VER["$pkg"]="$ver"
		log "Resolved ${pkg} version: ${ver}"
	done
}

# Check whether apk_name is listed in every live SHA256SUMS manifest and reachable via HTTP HEAD.
is_apk_published() {
	local base_url="$1" apk_name="$2"
	local series arch sums_path feed_url
	# Verify apk_name appears in SHA256SUMS and responds to HTTP HEAD for every series/arch
	for series in "${SERIES_ARRAY[@]}"; do
		for arch in "${ARCHS[@]}"; do
			sums_path="${SUMS_FILES[${series}/${arch}]}"
			feed_url="${base_url}/${series}/${arch}"
			if ! awk -v f="$apk_name" '{ name=$2; sub(/^\*/, "", name); sub(/^\.\//, "", name); if (name == f) found=1 } END { exit !found }' "$sums_path" \
				|| ! curl_fetch -I "${feed_url}/${apk_name}" >/dev/null 2>&1; then
				log "Missing in feed: ${feed_url}/${apk_name}"
				return 1
			fi
		done
	done
	return 0
}

# On scheduled runs, keep only packages missing from the live GitHub Pages feed.
filter_scheduled_packages() {
	BUILD_PKGS=("${CANDIDATE_PKGS[@]}")
	[ "$EVENT_NAME" = "schedule" ] || return 0

	# Normalize GitHub Pages base URL and skip filtering if unavailable
	local base_url="${PAGES_BASE_URL:-}"
	base_url="${base_url%/}"
	if [ -z "$base_url" ]; then
		printf '::warning::GitHub Pages base URL is empty; proceeding with scheduled build\n'
		return 0
	fi
	[ "${#ARCHS[@]}" -gt 0 ] || return 0

	# Download live SHA256SUMS manifests for all series/arch pairs (full build if any is missing)
	init_tmp_dir
	local series arch sums_path http_code
	for series in "${SERIES_ARRAY[@]}"; do
		for arch in "${ARCHS[@]}"; do
			sums_path="${TMP_DIR}/${series}-${arch}.SHA256SUMS"
			http_code="$(curl_http_code "${base_url}/${series}/${arch}/SHA256SUMS" "$sums_path")"
			if [ "$http_code" != "200" ] || [ ! -s "$sums_path" ]; then
				log "No existing feed index at ${base_url}/${series}/${arch}/SHA256SUMS (HTTP ${http_code}); full build required."
				return 0
			fi
			SUMS_FILES["${series}/${arch}"]="$sums_path"
		done
	done

	# Queue only candidate packages not yet published in the live feed
	BUILD_PKGS=()
	local pkg apk_name
	for pkg in "${CANDIDATE_PKGS[@]}"; do
		apk_name="${pkg}-${RESOLVED_VER[$pkg]}-r1.apk"
		if is_apk_published "$base_url" "$apk_name"; then
			log "Already published: ${apk_name}"
		else
			log "Scheduling build for ${pkg}."
			BUILD_PKGS+=("$pkg")
		fi
	done
}

# Export resolved build matrix configuration and flags to job outputs.
emit_outputs() {
	# Disable signing and Pages deployment on untrusted pull_request runs
	local sign_and_upload="true" deploy="${INPUT_DEPLOY:-true}"
	if [ "$EVENT_NAME" = "pull_request" ]; then
		sign_and_upload="false"
		deploy="false"
	fi

	# Build CSV package/version outputs or skip the build if no packages are queued
	local should_build="true" final_packages="" final_pkg_versions="" pkg
	if [ "${#BUILD_PKGS[@]}" -eq 0 ]; then
		should_build="false"
		if [ "$EVENT_NAME" = "schedule" ]; then
			printf '::notice::All target packages are already up to date in GitHub Pages feed; skipping build and publish.\n'
		else
			printf '::notice::No non-Markdown package or build changes detected; skipping build.\n'
		fi
	else
		final_packages="$(join_csv "${BUILD_PKGS[@]}")"
		local -a ver_pairs=()
		for pkg in "${BUILD_PKGS[@]}"; do
			ver_pairs+=("${pkg}=${RESOLVED_VER[$pkg]}")
		done
		final_pkg_versions="$(join_csv "${ver_pairs[@]}")"
		log "Packages to build: ${final_packages} (${final_pkg_versions})"
	fi

	# Emit all resolved matrix parameters to GITHUB_OUTPUT
	write_output "openwrt_versions" "$VERSIONS_JSON"
	write_output "packages" "$final_packages"
	write_output "targets" "$TARGETS_JSON"
	write_output "sign_and_upload" "$sign_and_upload"
	write_output "deploy_pages" "$deploy"
	write_output "keep_versions" "$KEEP_VERSIONS"
	write_output "version_mode" "$VERSION_MODE"
	write_output "package_versions" "$final_pkg_versions"
	write_output "should_build" "$should_build"
}

main() {
	resolve_openwrt_versions
	resolve_targets
	discover_feed_packages
	select_candidate_packages
	resolve_package_versions
	filter_scheduled_packages
	emit_outputs
}

main "$@"
