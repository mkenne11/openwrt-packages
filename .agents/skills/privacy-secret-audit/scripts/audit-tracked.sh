#!/usr/bin/env bash
# Audit git-tracked files and recent commit metadata for secrets, sensitive network details, and PII.
# Redacts matched secret values and optionally exits non-zero (--strict) when findings are detected.
set -euo pipefail

# Default CLI flags and allowed commit email
INCLUDE_PLACEHOLDERS=0
STRICT=0
COMMIT_LIMIT=20
ALLOWED_EMAIL="12181805+mkenne11@users.noreply.github.com"

# Print CLI usage and options.
usage() {
	cat <<'EOF'
Audit git-tracked files and recent commit metadata for secrets, sensitive
network details, and personal information.

Usage:
  .agents/skills/privacy-secret-audit/scripts/audit-tracked.sh [options]

Options:
      --include-placeholders  Do not filter standard doc placeholders (192.168.1.1, 76.76.2.11, etc.)
      --commits <N>           Number of recent commits to check for non-noreply emails (default: 20)
      --strict                Exit non-zero if any findings are reported
  -h, --help                  Show this help message
EOF
}

# Print a formatted audit section header.
section() {
	printf '\n=== %s ===\n' "$1"
}

# Increment total category findings and mark current section dirty.
record_finding() {
	FINDINGS=$((FINDINGS + 1))
	SECTION_FOUND=1
}

# Scan tracked files with git grep, optionally filtering placeholder matches, and report hits.
scan_pattern() {
	local label="$1" grep_flags="$2" pattern="$3" exclude_regex="${4:-}"
	local hits

	# Search tracked files for the pattern
	# shellcheck disable=SC2086
	hits="$(git grep -n -I ${grep_flags} "$pattern" "${PATHSPECS[@]}" || true)"

	# Filter out known documentation placeholders unless --include-placeholders is set
	if [ "$INCLUDE_PLACEHOLDERS" -eq 0 ] && [ -n "$exclude_regex" ] && [ -n "$hits" ]; then
		hits="$(printf '%s\n' "$hits" | grep -vE "$exclude_regex" || true)"
	fi

	# Report any remaining matches
	if [ -n "$hits" ]; then
		printf '[REVIEW] %s:\n%s\n' "$label" "$hits"
		record_finding
	fi
}

# Parse CLI arguments.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			--include-placeholders) INCLUDE_PLACEHOLDERS=1; shift ;;
			--commits)              COMMIT_LIMIT="${2:?missing value for $1}"; shift 2 ;;
			--strict)               STRICT=1; shift ;;
			-h|--help)              usage; exit 0 ;;
			*)                      printf '[privacy-audit] ERROR: Unknown option: %s\n' "$1" >&2; exit 2 ;;
		esac
	done
}

# Scan tracked filenames, secret patterns (redacted), and non-placeholder Control D IDs.
audit_secrets() {
	section "1. SECRETS (PRIVATE KEYS, API KEYS, TOKENS, PASSWORDS)"
	SECTION_FOUND=0

	# Check for forbidden sensitive filenames tracked in git
	local forbidden secret_regex secret_hits cd_uid_hits
	forbidden="$(git ls-files | grep -iE '(private-key|\.key$|\.p12$|\.pfx$|mcp_config\.json$|(^|/)\.env($|\.)|(^|/)id_(rsa|ed25519|ecdsa)$)' || true)"
	if [ -n "$forbidden" ]; then
		printf '[HIGH] Sensitive filename(s) tracked in git:\n%s\n' "$forbidden"
		record_finding
	fi

	# Redact matched secret line content (report file:line only)
	secret_regex='BEGIN (RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY|github_pat_[A-Za-z0-9_]+|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|sk-[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]+|Authorization:[[:space:]]*(Bearer|Basic|Token)[[:space:]]+[^[:space:]"$]+|(password|passwd)[[:space:]]*[:=][[:space:]]*["'\'']?[^[:space:]"'\''$]+'
	secret_hits="$(git grep -n -I -E "$secret_regex" "${PATHSPECS[@]}" | cut -d: -f1,2 | sort -u || true)"
	if [ -n "$secret_hits" ]; then
		printf '[HIGH] Potential secret pattern(s) detected (values redacted):\n'
		printf '%s\n' "$secret_hits" | sed 's/^/  - /'
		record_finding
	fi

	# Check for non-placeholder Control D resolver IDs (values redacted)
	cd_uid_hits="$(git grep -n -I -E "cd_uid[[:space:]]+['\"][^'\"]+['\"]" "${PATHSPECS[@]}" | grep -vE "YOUR_RESOLVER_ID|abc123def4" || true)"
	if [ -n "$cd_uid_hits" ]; then
		printf '[HIGH] Non-placeholder Control D cd_uid detected (values redacted):\n'
		printf '%s\n' "$cd_uid_hits" | cut -d: -f1,2 | sed 's/^/  - /'
		record_finding
	fi

	[ "$SECTION_FOUND" -eq 0 ] && printf 'Clean (no secrets detected in tracked files).\n'
	return 0
}

# Scan tracked files for non-placeholder IPs, VLANs, internal hostnames, and MAC addresses.
audit_network() {
	section "2. SENSITIVE NETWORK DETAILS (IPS, VLANS, HOSTNAMES, MACS)"
	SECTION_FOUND=0

	# Run network-identifier pattern scans across tracked files
	scan_pattern "IPv4 address(es) found" "-E" '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' \
		'192\.168\.1\.1|0\.0\.0\.0|127\.0\.0\.1|76\.76\.2\.11|255\.255\.255\.|PKG_VERSION|OPENWRT_VERSION|ctrld-1\.5\.|go-1\.'
	scan_pattern "Private/link-local IPv6 address(es) found" "-iE" '\b(fe80|fc[0-9a-f]{2}|fd[0-9a-f]{2}):[0-9a-f:]+'
	scan_pattern "VLAN / tagged interface reference(s) found" "-iE" '\bvlan[._-]?[0-9]+\b|\b(eth|br-lan|wan|lan)[0-9]*\.[0-9]+\b|option[[:space:]]+vid[[:space:]]'
	scan_pattern "Internal hostname(s) found" "-iE" '[a-zA-Z0-9_-]+\.(lan|local|home|internal|corp|home\.arpa)\b'
	scan_pattern "MAC address(es) found" "-E" '\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b'

	[ "$SECTION_FOUND" -eq 0 ] && printf 'Clean (no non-placeholder network details detected).\n'
	return 0
}

# Scan tracked files for personal emails, local user home paths, and social account links.
audit_pii() {
	section "3. PERSONAL DETAILS (USERNAMES, SOCIAL ACCOUNTS, EMAILS)"
	SECTION_FOUND=0

	# Run PII pattern scans across tracked files
	scan_pattern "Email address(es) found" "-E" '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' \
		"${ALLOWED_EMAIL//./\\.}|example\.(com|org|net)|users\.noreply\.github\.com|root@192\.168\.1\.1"
	scan_pattern "Local user home path(s) found" "-E" '(/home/|/Users/|C:\\Users\\)[A-Za-z0-9._-]+'
	scan_pattern "Social account link(s) found" "-iE" '(twitter\.com|x\.com|linkedin\.com/in|instagram\.com|facebook\.com|reddit\.com/u/|t\.me/|bsky\.app/profile|discord\.gg/)[A-Za-z0-9._-]+'

	[ "$SECTION_FOUND" -eq 0 ] && printf 'Clean (no personal emails, home paths, or social IDs detected).\n'
	return 0
}

# Verify recent git commits use the allowed GitHub noreply email address.
audit_commits() {
	section "4. GIT COMMIT METADATA (LAST ${COMMIT_LIMIT} COMMITS)"

	# Check recent commit author and committer addresses against ALLOWED_EMAIL
	local bad_commits
	bad_commits="$(git log -n "$COMMIT_LIMIT" --format='%h %an <%ae> | %cn <%ce> | %s' | grep -vF "<${ALLOWED_EMAIL}>" || true)"
	if [ -n "$bad_commits" ]; then
		printf '[REVIEW] Commit(s) not using %s:\n%s\n' "$ALLOWED_EMAIL" "$bad_commits"
		record_finding
	else
		printf 'Clean (all checked commits use %s).\n' "$ALLOWED_EMAIL"
	fi
}

# Entrypoint initializing repo root and running all four audit sections.
main() {
	# Parse flags and switch to repository root
	parse_args "$@"
	REPO_ROOT="$(git rev-parse --show-toplevel)"
	cd "$REPO_ROOT"

	# Exclude this skill's own pattern definitions from content scans
	PATHSPECS=(-- . ':!.agents/skills/privacy-secret-audit/')
	FINDINGS=0
	SECTION_FOUND=0

	# Execute all audit categories
	audit_secrets
	audit_network
	audit_pii
	audit_commits

	# Print summary and enforce --strict exit status
	printf '\nAudit complete: %d category finding(s).\n' "$FINDINGS"
	if [ "$STRICT" -eq 1 ] && [ "$FINDINGS" -gt 0 ]; then
		exit 1
	fi
}

main "$@"
