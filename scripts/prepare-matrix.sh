#!/usr/bin/env bash
# Resolve OpenWrt release versions, deduplicated targets, candidate packages,
# and target versions for the build-publish-packages GitHub Actions workflow.
set -euo pipefail

# Read workflow/event environment variables with safe defaults for local runs
OPENWRT_VERSIONS="${OPENWRT_VERSIONS:-}"
EVENT_NAME="${EVENT_NAME:-}"
GITHUB_REF_NAME="${GITHUB_REF_NAME:-}"
PR_BASE_SHA="${PR_BASE_SHA:-}"
PUSH_BEFORE_SHA="${PUSH_BEFORE_SHA:-}"
PAGES_BASE_URL="${PAGES_BASE_URL:-}"
INPUT_VERSIONS="${INPUT_VERSIONS:-}"
INPUT_PACKAGES="${INPUT_PACKAGES:-}"
INPUT_TARGETS="${INPUT_TARGETS:-}"
INPUT_DEPLOY="${INPUT_DEPLOY:-}"
INPUT_KEEP_VERSIONS="${INPUT_KEEP_VERSIONS:-}"
INPUT_VERSION_MODE="${INPUT_VERSION_MODE:-}"
INPUT_PACKAGE_VERSIONS="${INPUT_PACKAGE_VERSIONS:-}"
GH_TOKEN="${GH_TOKEN:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"
TMP_DIR=""

cleanup() {
	if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
}
trap cleanup EXIT

write_output() {
	if [ -n "$GITHUB_OUTPUT" ]; then
		printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
	else
		printf '%s=%s\n' "$1" "$2"
	fi
}

# Resolve default OpenWrt release versions from workflow env
mapfile -t DEFAULT_VERSIONS < <(printf '%s\n' "${OPENWRT_VERSIONS}" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || true)

RAW_VERSIONS=()

# Select OpenWrt versions from manual input, release branch name, or workflow defaults
if [ -n "$INPUT_VERSIONS" ]; then
	mapfile -t RAW_VERSIONS < <(printf '%s\n' "$INPUT_VERSIONS" | tr ',[]"' '\n' | awk 'NF')
elif [[ "${GITHUB_REF_NAME}" == openwrt-* ]]; then
	branch_ver="${GITHUB_REF_NAME#openwrt-}"
	for v in "${DEFAULT_VERSIONS[@]}"; do
		if [ "$v" = "$branch_ver" ] || [[ "$v" == "${branch_ver}."* ]]; then
			RAW_VERSIONS+=("$v")
		fi
	done
	[ "${#RAW_VERSIONS[@]}" -gt 0 ] || RAW_VERSIONS=("$branch_ver")
else
	RAW_VERSIONS=("${DEFAULT_VERSIONS[@]}")
fi

# Abort if no OpenWrt release versions could be determined
if [ "${#RAW_VERSIONS[@]}" -eq 0 ]; then
	echo "::error::OPENWRT_VERSIONS must contain at least one OpenWrt version"
	exit 1
fi

# Validate each version, expand major.minor series to full release versions, and deduplicate
VERSIONS_ARRAY=()
SERIES_ARRAY=()
for raw in "${RAW_VERSIONS[@]}"; do
	if [[ "$raw" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
		ver="$raw"
		series="${BASH_REMATCH[1]}"
	elif [[ "$raw" =~ ^([0-9]+\.[0-9]+)$ ]]; then
		series="${BASH_REMATCH[1]}"
		ver=""
		for v in "${DEFAULT_VERSIONS[@]}"; do
			if [[ "$v" == "${series}."* ]]; then
				ver="$v"
				break
			fi
		done
		if [ -z "$ver" ]; then
			echo "::error::OpenWrt series '${raw}' requires a full release version (e.g. ${raw}.6) for native SDK download"
			exit 1
		fi
	else
		echo "::error::Invalid OpenWrt version '${raw}' (expected e.g. 25.12.6)"
		exit 1
	fi
	[[ " ${VERSIONS_ARRAY[*]} " == *" ${ver} "* ]] || VERSIONS_ARRAY+=("$ver")
	[[ " ${SERIES_ARRAY[*]} " == *" ${series} "* ]] || SERIES_ARRAY+=("$series")
done

# Serialize deduplicated OpenWrt release versions as a JSON array for matrix input
VERSIONS_JSON="["
for i in "${!VERSIONS_ARRAY[@]}"; do
	[ "$i" -gt 0 ] && VERSIONS_JSON+=","
	VERSIONS_JSON+="\"${VERSIONS_ARRAY[$i]}\""
done
VERSIONS_JSON+="]"
echo "Resolved OpenWrt versions: ${VERSIONS_JSON} (series: ${SERIES_ARRAY[*]})"

# Supported targets & shared package architectures:
#   - mediatek/filogic -> aarch64_cortex-a53
#   - mediatek/mt7622  -> aarch64_cortex-a53
# Both targets share the aarch64_cortex-a53 package architecture, so CI builds
# once per unique architecture (defaulting to mediatek/filogic) and deduplicates
# any manually supplied targets that map to the same architecture.
RAW_TARGETS="${INPUT_TARGETS:-[\"mediatek/filogic\"]}"
DEDUP_TARGETS=()
ARCHS=()
declare -A SEEN_ARCH_TARGET=()

# Parse requested targets and map each to its OpenWrt package architecture
while IFS= read -r target; do
	target="$(printf '%s' "$target" | tr -d '[:space:]')"
	[ -n "$target" ] || continue
	case "$target" in
		mediatek/filogic|mediatek/mt7622) arch="aarch64_cortex-a53" ;;
		*) arch="" ;;
	esac

	# Keep only the first target per architecture and skip duplicate-arch entries
	if [ -n "$arch" ]; then
		if [ -n "${SEEN_ARCH_TARGET[$arch]:-}" ]; then
			echo "::notice::Skipping duplicate ${arch} target '${target}' (already covered by '${SEEN_ARCH_TARGET[$arch]}'; both mediatek/filogic and mediatek/mt7622 share ${arch})."
			continue
		fi
		SEEN_ARCH_TARGET["$arch"]="$target"
		ARCHS+=("$arch")
		if [ "$arch" = "aarch64_cortex-a53" ]; then
			echo "Selected SDK target '${target}' for architecture '${arch}' (supports both mediatek/filogic and mediatek/mt7622)."
		else
			echo "Selected SDK target '${target}' for architecture '${arch}'."
		fi
	fi
	DEDUP_TARGETS+=("$target")
done < <(printf '%s\n' "$RAW_TARGETS" | tr -d '[]"' | tr ',' '\n')

[ "${#DEDUP_TARGETS[@]}" -gt 0 ] || { echo "::error::No valid OpenWrt targets resolved from '${RAW_TARGETS}'"; exit 1; }

# Serialize deduplicated targets as a JSON array for the build matrix
TARGETS="["
for i in "${!DEDUP_TARGETS[@]}"; do
	[ "$i" -gt 0 ] && TARGETS+=","
	TARGETS+="\"${DEDUP_TARGETS[$i]}\""
done
TARGETS+="]"
echo "Resolved deduplicated build targets: ${TARGETS} (architectures: ${ARCHS[*]:-unknown})"

# Enforce unsigned compile-only mode on pull requests; sign & deploy on trusted events
if [ "$EVENT_NAME" = "pull_request" ]; then
	SIGN_AND_UPLOAD="false"
	DEPLOY="false"
else
	SIGN_AND_UPLOAD="true"
	DEPLOY="${INPUT_DEPLOY:-true}"
fi
KEEP_VERSIONS="${INPUT_KEEP_VERSIONS:-5}"
VERSION_MODE="${INPUT_VERSION_MODE:-latest}"

# Discover all feed packages and index by package name
mapfile -t ALL_PKG_PATHS < <(make -s list-packages)
declare -A PKG_PATH=()
ALL_PKGS=()
for p in "${ALL_PKG_PATHS[@]}"; do
	[ -n "$p" ] || continue
	name="$(basename "$p")"
	PKG_PATH["$name"]="$p"
	ALL_PKGS+=("$name")
done
[ "${#ALL_PKGS[@]}" -gt 0 ] || { echo "::error::No feed packages discovered"; exit 1; }

# Determine candidate packages based on trigger event
CANDIDATE_PKGS=()
if [ "$EVENT_NAME" = "workflow_dispatch" ] && [ -n "$INPUT_PACKAGES" ] && [ "$INPUT_PACKAGES" != "all" ]; then
	IFS=',' read -r -a CANDIDATE_PKGS <<< "$INPUT_PACKAGES"
elif [ "$EVENT_NAME" = "pull_request" ] || [ "$EVENT_NAME" = "push" ]; then
	BASE_SHA=""
	if [ "$EVENT_NAME" = "pull_request" ]; then
		BASE_SHA="$PR_BASE_SHA"
	elif [ -n "$PUSH_BEFORE_SHA" ] && [[ ! "$PUSH_BEFORE_SHA" =~ ^0+$ ]]; then
		BASE_SHA="$PUSH_BEFORE_SHA"
	fi

	if [ -z "$BASE_SHA" ] || ! git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
		echo "Base commit unavailable; selecting all feed packages."
		CANDIDATE_PKGS=("${ALL_PKGS[@]}")
	else
		mapfile -t RAW_CHANGED_FILES < <(git diff --name-only "${BASE_SHA}...HEAD")
		CHANGED_FILES=()
		for f in "${RAW_CHANGED_FILES[@]}"; do
			case "$f" in
				*.md) continue ;;
				*) CHANGED_FILES+=("$f") ;;
			esac
		done

		BUILD_ALL=0
		for f in "${CHANGED_FILES[@]}"; do
			case "$f" in
				scripts/*|.github/workflows/*|keys/*)
					BUILD_ALL=1
					break
					;;
				Makefile)
					# Compile-test all packages on PR Makefile edits, without forcing full redeploy on push
					if [ "$EVENT_NAME" = "pull_request" ]; then
						BUILD_ALL=1
						break
					fi
					;;
			esac
		done

		# Rebuild all packages when shared files changed; otherwise include only modified packages
		if [ "$BUILD_ALL" -eq 1 ]; then
			CANDIDATE_PKGS=("${ALL_PKGS[@]}")
		else
			for name in "${ALL_PKGS[@]}"; do
				for f in "${CHANGED_FILES[@]}"; do
					if [[ "$f" == "${PKG_PATH[$name]}/"* ]]; then
						CANDIDATE_PKGS+=("$name")
						break
					fi
				done
			done
		fi
	fi
else
	CANDIDATE_PKGS=("${ALL_PKGS[@]}")
fi

# Parse optional per-package version overrides (pkg=ver,...)
declare -A OVERRIDES=()
if [ -n "$INPUT_PACKAGE_VERSIONS" ]; then
	IFS=',' read -r -a OVR_ITEMS <<< "$INPUT_PACKAGE_VERSIONS"
	for item in "${OVR_ITEMS[@]}"; do
		[ -n "$item" ] || continue
		OVERRIDES["${item%%=*}"]="${item#*=}"
	done
fi

# Resolve target version for each candidate package from overrides, GitHub releases, or pinned Makefile
declare -A RESOLVED_VER=()
for pkg in "${CANDIDATE_PKGS[@]}"; do
	[ -n "${PKG_PATH[$pkg]:-}" ] || { echo "::error::Unknown package '${pkg}'"; exit 1; }
	mk="${PKG_PATH[$pkg]}/Makefile"
	pinned_ver="$(sed -nE 's|^PKG_VERSION:=(.*)$|\1|p' "$mk" | head -n 1)"
	ovr="${OVERRIDES[$pkg]:-}"
	ovr="${ovr#v}"

	# Apply version precedence: explicit override > latest/unpinned GitHub release > pinned Makefile
	if [ -n "$ovr" ] && [ "$ovr" != "latest" ] && [ "$ovr" != "pinned" ]; then
		ver="$ovr"
	elif [ "$ovr" = "latest" ] || [ "$pinned_ver" = "latest" ] || { [ -z "$ovr" ] && [ "$VERSION_MODE" = "latest" ]; }; then
		repo="$(sed -nE \
			-e 's|^[[:space:]]*PKG_SOURCE_URL:=.*(codeload\.)?github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+).*|\2|p' \
			-e 's|^[[:space:]]*URL:=.*github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+).*|\1|p' \
			"$mk" | head -n 1 || true)"
		repo="${repo%.git}"
		# Query GitHub API for the latest release tag when a GitHub repository URL is found
		if [ -n "$repo" ]; then
			curl_args=(
				-fsSL --retry 3 --retry-delay 5
				-H "Accept: application/vnd.github+json"
			)
			[ -n "$GH_TOKEN" ] && curl_args+=(-H "Authorization: Bearer ${GH_TOKEN}")
			tag="$(curl "${curl_args[@]}" "https://api.github.com/repos/${repo}/releases/latest" \
				| sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
			[ -n "$tag" ] || { echo "::error::Failed to resolve latest release tag for ${pkg} (github.com/${repo})"; exit 1; }
			ver="${tag#v}"
		# Fail if an unpinned PKG_VERSION:=latest package lacks a GitHub URL; otherwise fall back to pinned
		elif [ "$pinned_ver" = "latest" ]; then
			echo "::error::Package '${pkg}' uses PKG_VERSION:=latest but has no GitHub release URL in ${mk}"
			exit 1
		else
			ver="$pinned_ver"
		fi
	else
		ver="$pinned_ver"
	fi
	RESOLVED_VER["$pkg"]="$ver"
	echo "Resolved ${pkg} version: ${ver}"
done

# On scheduled runs, keep only packages missing from the live GitHub Pages feed
BUILD_PKGS=("${CANDIDATE_PKGS[@]}")
if [ "$EVENT_NAME" = "schedule" ]; then
	BASE_URL="${PAGES_BASE_URL%/}"
	if [ -z "$BASE_URL" ]; then
		echo "::warning::GitHub Pages base URL is empty; proceeding with scheduled build"
	else
		# Download live SHA256SUMS manifests from GitHub Pages for each series and architecture
		if [ "${#ARCHS[@]}" -gt 0 ]; then
			TMP_DIR="$(mktemp -d)"
			declare -A SUMS_FILES=()
			INDEX_MISSING=0
			for series in "${SERIES_ARRAY[@]}"; do
				for arch in "${ARCHS[@]}"; do
					sums_path="${TMP_DIR}/${series}-${arch}.SHA256SUMS"
					http_code="$(curl -sSL -w '%{http_code}' -o "$sums_path" "${BASE_URL}/${series}/${arch}/SHA256SUMS" || printf '000')"
					if [ "$http_code" != "200" ] || [ ! -s "$sums_path" ]; then
						echo "No existing feed index at ${BASE_URL}/${series}/${arch}/SHA256SUMS (HTTP ${http_code}); full build required."
						INDEX_MISSING=1
						break 2
					fi
					SUMS_FILES["${series}/${arch}"]="$sums_path"
				done
			done

			# Compare each candidate <pkg>-<ver>-r1.apk against the live feed and queue missing ones
			if [ "$INDEX_MISSING" -eq 0 ]; then
				BUILD_PKGS=()
				for pkg in "${CANDIDATE_PKGS[@]}"; do
					apk_name="${pkg}-${RESOLVED_VER[$pkg]}-r1.apk"
					missing=0
					for series in "${SERIES_ARRAY[@]}"; do
						for arch in "${ARCHS[@]}"; do
							sums_path="${SUMS_FILES[${series}/${arch}]}"
							feed_url="${BASE_URL}/${series}/${arch}"
							if ! awk -v f="$apk_name" '{ name=$2; sub(/^\*/, "", name); sub(/^\.\//, "", name); if (name == f) found=1 } END { exit !found }' "$sums_path" \
								|| ! curl -fsSLI "${feed_url}/${apk_name}" >/dev/null 2>&1; then
								echo "Missing in feed: ${feed_url}/${apk_name}; scheduling build for ${pkg}."
								missing=1
								break 2
							fi
						done
					done
					# Add package to build queue if missing from any live feed index, else log as current
					if [ "$missing" -eq 1 ]; then
						BUILD_PKGS+=("$pkg")
					else
						echo "Already published: ${apk_name}"
					fi
				done
			fi
		fi
	fi
fi

# Finalize build package list and export resolved matrix outputs (skipping build if up to date)
SHOULD_BUILD="true"
FINAL_PACKAGES=""
FINAL_PKG_VERSIONS=""
if [ "${#BUILD_PKGS[@]}" -eq 0 ]; then
	SHOULD_BUILD="false"
	if [ "$EVENT_NAME" = "schedule" ]; then
		echo "::notice::All target packages are already up to date in GitHub Pages feed; skipping build and publish."
	else
		echo "::notice::No non-Markdown package or build changes detected; skipping build."
	fi
else
	FINAL_PACKAGES="$(IFS=','; echo "${BUILD_PKGS[*]}")"
	VER_PAIRS=()
	for pkg in "${BUILD_PKGS[@]}"; do
		VER_PAIRS+=("${pkg}=${RESOLVED_VER[$pkg]}")
	done
	FINAL_PKG_VERSIONS="$(IFS=','; echo "${VER_PAIRS[*]}")"
	echo "Packages to build: ${FINAL_PACKAGES} (${FINAL_PKG_VERSIONS})"
fi

# Export resolved matrix configuration and build flags to job outputs
write_output "openwrt_versions" "${VERSIONS_JSON}"
write_output "packages" "${FINAL_PACKAGES}"
write_output "targets" "${TARGETS}"
write_output "sign_and_upload" "${SIGN_AND_UPLOAD}"
write_output "deploy_pages" "${DEPLOY}"
write_output "keep_versions" "${KEEP_VERSIONS}"
write_output "version_mode" "${VERSION_MODE}"
write_output "package_versions" "${FINAL_PKG_VERSIONS}"
write_output "should_build" "${SHOULD_BUILD}"
