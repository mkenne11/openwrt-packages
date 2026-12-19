#!/usr/bin/env bash
# Fetch the latest (or specified) Control-D-Inc/ctrld release tarball and compute its SHA-256 checksum.
# Pins PKG_VERSION, PKG_RELEASE:=1, and PKG_HASH in packages/net/ctrld/Makefile.
set -euo pipefail

# Locate target package Makefile
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PKG_MAKEFILE="$(cd -- "${SCRIPT_DIR}/.." && pwd)/Makefile"
TMP_TAR=""

# Print CLI usage and examples.
usage() {
	cat <<'EOF'
Pin PKG_VERSION, PKG_RELEASE:=1, and PKG_HASH in packages/net/ctrld/Makefile.

Usage:
  packages/net/ctrld/scripts/update-version.sh [version]
EOF
}

# Print a prefixed informational message to stdout.
log() {
	printf '[update-version] %s\n' "$*"
}

# Print an error message to stderr and exit with status 1.
die() {
	printf '[update-version] ERROR: %s\n' "$*" >&2
	exit 1
}

# Remove temporary tarball on exit.
cleanup() {
	if [ -n "${TMP_TAR:-}" ]; then
		rm -f "$TMP_TAR"
	fi
}
trap cleanup EXIT

# Resolve explicit version argument or query GitHub API for the latest release tag.
resolve_version() {
	if [ -n "${1:-}" ]; then
		printf '%s\n' "${1#v}"
		return 0
	fi
	# Build GitHub API request headers (authenticating when a token is available)
	log "Querying latest release tag from github.com/Control-D-Inc/ctrld..." >&2
	local -a curl_args=(-fsSL -H "Accept: application/vnd.github+json")
	local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
	[ -n "$token" ] && curl_args+=(-H "Authorization: Bearer ${token}")

	# Fetch latest release metadata, extract tag_name, and strip any leading 'v'
	local tag
	tag="$(curl "${curl_args[@]}" "https://api.github.com/repos/Control-D-Inc/ctrld/releases/latest" \
		| sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
	[ -n "$tag" ] || die "Failed to determine latest tag from GitHub API"
	printf '%s\n' "${tag#v}"
}

# Entrypoint resolving version, computing SHA-256, and updating packages/net/ctrld/Makefile.
main() {
	if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
		usage
		exit 0
	fi

	# Resolve target version and prepare release tarball download URL
	local version tarball_url sha256
	version="$(resolve_version "${1:-}")"
	tarball_url="https://codeload.github.com/Control-D-Inc/ctrld/tar.gz/v${version}?"
	TMP_TAR="$(mktemp)"

	# Download upstream release tarball to a temporary file
	log "Downloading ${tarball_url}..."
	curl -fL --progress-bar "$tarball_url" -o "$TMP_TAR"

	# Compute SHA-256 checksum of the downloaded tarball
	sha256="$(sha256sum "$TMP_TAR" | awk '{print $1}')"
	[ -n "$sha256" ] || die "Failed to compute SHA-256"

	# Pin resolved version, release 1, and SHA-256 hash in package Makefile
	log "Updating ${PKG_MAKEFILE} (PKG_VERSION=${version}, PKG_RELEASE=1, PKG_HASH=${sha256})..."
	sed -i -E \
		-e "s|^PKG_VERSION:=.*|PKG_VERSION:=${version}|" \
		-e "s|^PKG_RELEASE:=.*|PKG_RELEASE:=1|" \
		-e "s|^PKG_HASH:=.*|PKG_HASH:=${sha256}|" \
		"$PKG_MAKEFILE"

	log "Done."
}

main "$@"
