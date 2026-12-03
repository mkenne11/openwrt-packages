#!/usr/bin/env bash
# Upload and install a built ctrld OpenWrt 25.12+ .apk package onto a router over SSH.
# Auto-detects router architecture, verifies upload SHA-256, installs the package, and optionally configures UCI.
set -euo pipefail

# Default CLI options and repository paths
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../../.." && pwd)"

ROUTER_HOST=""
SSH_PORT="22"
SSH_IDENTITY=""
APK_PATH=""
PUB_KEY_PATH=""
ALLOW_UNTRUSTED=0
CD_UID=""
CONFIG_FILE=""
FIX_DNSMASQ_CONFDIR=0
ENABLE_SERVICE=0

# Print CLI usage, options, and examples.
usage() {
	cat <<'EOF'
Install a built ctrld OpenWrt 25.12+ .apk package onto a router over SSH.

Usage:
  net/ctrld/scripts/install-openwrt.sh --host <root@router-ip> [options]

Options:
  -H, --host <host>           Router SSH target (e.g. 192.168.1.1 or root@192.168.1.1)
  -p, --port <port>           SSH port (default: 22)
  -i, --identity <keyfile>    SSH private key file
  -f, --apk <file.apk>        Path to ctrld-*.apk (auto-detected in dist/<series>/<arch> if omitted)
  -k, --pub-key <file.pem>    ECDSA public key to install into /etc/apk/keys/custom-feed.pem
      --allow-untrusted       Force `apk add --allow-untrusted` (default when no public key is provided)
      --cd <resolver-id>      Configure Control D Resolver ID in UCI, enable & start ctrld
      --config <ctrld.toml>   Upload local ctrld.toml to /etc/controld/ctrld.toml, enable & start ctrld
      --fix-dnsmasq-confdir   Set UCI ctrld.main.fix_dnsmasq_confdir='1' (opt-in dnsmasq helper)
      --enable                Enable and start /etc/init.d/ctrld after installation
                              (disabled by default unless --cd, --config, or --enable is passed)
  -h, --help                  Show this help message

Examples:
  ./net/ctrld/scripts/install-openwrt.sh --host root@192.168.1.1 --cd abc123def4
  ./net/ctrld/scripts/install-openwrt.sh --host 192.168.1.1 --apk dist/25.12/aarch64_cortex-a53/ctrld-1.5.11-r1.apk --config ./ctrld.toml
EOF
}

# Print a prefixed informational message to stdout.
log() {
	printf '[install-openwrt] %s\n' "$*"
}

# Print a prefixed error message to stderr and exit with status 1.
die() {
	printf '[install-openwrt] ERROR: %s\n' "$*" >&2
	exit 1
}

# Verify a required command is available in PATH.
require_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# Safely single-quote a string for remote POSIX sh evaluation.
sh_quote() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Execute a command on the target router over SSH.
remote_exec() {
	ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$@"
}

# Stream file copy over SSH stdin so it works cleanly with OpenWrt Dropbear (no sftp-server required).
remote_copy() {
	local local_file="$1" remote_path="$2" remote_mode="${3:-0644}"
	local q_path q_mode
	q_path="$(sh_quote "$remote_path")"
	q_mode="$(sh_quote "$remote_mode")"
	ssh "${SSH_OPTS[@]}" "$SSH_TARGET" \
		"mkdir -p \"\$(dirname ${q_path})\" && cat > ${q_path} && chmod ${q_mode} ${q_path}" \
		< "$local_file"
}

# Parse and validate CLI arguments and SSH options.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			-H|--host)               ROUTER_HOST="${2:?missing value for $1}"; shift 2 ;;
			-p|--port)               SSH_PORT="${2:?missing value for $1}"; shift 2 ;;
			-i|--identity)           SSH_IDENTITY="${2:?missing value for $1}"; shift 2 ;;
			-f|--apk)                APK_PATH="${2:?missing value for $1}"; shift 2 ;;
			-k|--pub-key)            PUB_KEY_PATH="${2:?missing value for $1}"; shift 2 ;;
			--allow-untrusted)       ALLOW_UNTRUSTED=1; shift ;;
			--cd)                    CD_UID="${2:?missing value for $1}"; ENABLE_SERVICE=1; shift 2 ;;
			--config)                CONFIG_FILE="${2:?missing value for $1}"; ENABLE_SERVICE=1; shift 2 ;;
			--fix-dnsmasq-confdir)   FIX_DNSMASQ_CONFDIR=1; shift ;;
			--enable)                ENABLE_SERVICE=1; shift ;;
			-h|--help)               usage; exit 0 ;;
			*)                       die "Unknown option: $1 (use --help for usage)" ;;
		esac
	done

	require_cmd ssh
	require_cmd sha256sum
	[ -n "$ROUTER_HOST" ] || die "Missing required --host option (use --help for usage)"
	[ -z "$CONFIG_FILE" ] || [ -f "$CONFIG_FILE" ] || die "Config file not found: $CONFIG_FILE"
	[ -z "$PUB_KEY_PATH" ] || [ -f "$PUB_KEY_PATH" ] || die "Public key file not found: $PUB_KEY_PATH"

	case "$ROUTER_HOST" in
		*@*) SSH_TARGET="$ROUTER_HOST" ;;
		*)   SSH_TARGET="root@${ROUTER_HOST}" ;;
	esac

	SSH_OPTS=(-p "$SSH_PORT" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
	[ -n "$SSH_IDENTITY" ] && SSH_OPTS+=(-i "$SSH_IDENTITY")
	return 0
}

# Inspect router OpenWrt release, target, and APK architecture over SSH.
probe_router() {
	log "Connecting to ${SSH_TARGET} and inspecting OpenWrt environment..."
	local router_info
	router_info="$(remote_exec '
		if ! command -v apk >/dev/null 2>&1; then
			echo "ERR_NO_APK"
			exit 0
		fi
		[ -f /etc/openwrt_release ] && . /etc/openwrt_release
		ARCH="${DISTRIB_ARCH:-$(head -n 1 /etc/apk/arch 2>/dev/null || apk --print-arch 2>/dev/null || echo unknown)}"
		printf "RELEASE=%s\nTARGET=%s\nARCH=%s\n" \
			"${DISTRIB_RELEASE:-unknown}" "${DISTRIB_TARGET:-unknown}" "${ARCH}"
	')"

	[ "$router_info" != "ERR_NO_APK" ] || die "Target router does not have 'apk' installed. OpenWrt 25.12+ is required."

	ROUTER_RELEASE="$(printf '%s\n' "$router_info" | awk -F= '$1=="RELEASE"{print $2}')"
	ROUTER_TARGET="$(printf '%s\n' "$router_info" | awk -F= '$1=="TARGET"{print $2}')"
	ROUTER_ARCH="$(printf '%s\n' "$router_info" | awk -F= '$1=="ARCH"{print $2}')"
	ROUTER_SERIES="$(printf '%s\n' "$ROUTER_RELEASE" | awk -F. '{if (NF>=2) print $1 "." $2; else print $1}')"

	log "Detected router: OpenWrt ${ROUTER_RELEASE} | target=${ROUTER_TARGET} | arch=${ROUTER_ARCH}"
}

# Locate the matching .apk package in dist/ and detect any sibling signing public key.
locate_apk() {
	if [ -z "$APK_PATH" ]; then
		local series_dir="${REPO_ROOT}/dist/${ROUTER_SERIES}/${ROUTER_ARCH}"
		if [ -d "$series_dir" ]; then
			APK_PATH="$(find "$series_dir" -maxdepth 1 -type f -name 'ctrld-*.apk' | sort | tail -n 1 || true)"
		fi
		if [ -z "$APK_PATH" ] && [ -d "${REPO_ROOT}/dist" ]; then
			APK_PATH="$(find "${REPO_ROOT}/dist" -path "*/${ROUTER_ARCH}/ctrld-*.apk" -type f | sort | tail -n 1 || true)"
		fi
		[ -n "$APK_PATH" ] || die "No ctrld-*.apk found for router arch '${ROUTER_ARCH}' (target '${ROUTER_TARGET}'). Build it first with:
  ./scripts/build-apk.sh --target ${ROUTER_TARGET}"
		log "Auto-selected package: ${APK_PATH}"
	fi

	[ -f "$APK_PATH" ] || die "APK file not found: $APK_PATH"

	if [ -z "$PUB_KEY_PATH" ] && [ "$ALLOW_UNTRUSTED" -eq 0 ]; then
		local sibling_key
		sibling_key="$(dirname -- "$APK_PATH")/public-key.pem"
		if [ -f "$sibling_key" ]; then
			PUB_KEY_PATH="$sibling_key"
			log "Detected signing public key alongside APK: ${PUB_KEY_PATH}"
		fi
	fi

	[ -n "$PUB_KEY_PATH" ] || ALLOW_UNTRUSTED=1
}

# Upload files and execute verification, apk install, UCI config, and status checks remotely.
install_and_configure_remote() {
	if [ -n "$PUB_KEY_PATH" ]; then
		log "Installing public signing key to /etc/apk/keys/custom-feed.pem"
		remote_copy "$PUB_KEY_PATH" "/etc/apk/keys/custom-feed.pem" "0644"
	fi

	local apk_base remote_apk local_sha apk_add_flags=""
	apk_base="$(basename -- "$APK_PATH")"
	remote_apk="/tmp/${apk_base}"
	local_sha="$(sha256sum "$APK_PATH" | awk '{print $1}')"

	log "Uploading ${apk_base} to ${SSH_TARGET}:${remote_apk}..."
	remote_copy "$APK_PATH" "$remote_apk" "0644"

	if [ -n "$CONFIG_FILE" ]; then
		log "Uploading local config ${CONFIG_FILE} to /etc/controld/ctrld.toml..."
		remote_copy "$CONFIG_FILE" "/etc/controld/ctrld.toml" "0600"
	fi

	[ "$ALLOW_UNTRUSTED" -eq 1 ] && apk_add_flags="--allow-untrusted"

	log "Verifying upload, installing ${apk_base}, and applying configuration..."
	remote_exec "set -eu
		REMOTE_APK=$(sh_quote "$remote_apk")
		LOCAL_SHA=$(sh_quote "$local_sha")
		CD_UID=$(sh_quote "$CD_UID")
		FIX_DNSMASQ=$(sh_quote "$FIX_DNSMASQ_CONFDIR")
		ENABLE_SVC=$(sh_quote "$ENABLE_SERVICE")

		REMOTE_SHA=\"\$(sha256sum \"\$REMOTE_APK\" | awk '{print \$1}')\"
		if [ \"\$LOCAL_SHA\" != \"\$REMOTE_SHA\" ]; then
			rm -f \"\$REMOTE_APK\"
			echo \"SHA-256 verification failed after upload (local=\$LOCAL_SHA, remote=\$REMOTE_SHA)\" >&2
			exit 1
		fi

		apk update
		apk add ${apk_add_flags} \"\$REMOTE_APK\"
		rm -f \"\$REMOTE_APK\"

		if [ -n \"\$CD_UID\" ] || [ \"\$FIX_DNSMASQ\" -eq 1 ] || [ \"\$ENABLE_SVC\" -eq 1 ]; then
			[ -n \"\$CD_UID\" ] && uci set \"ctrld.main.cd_uid=\$CD_UID\"
			[ \"\$FIX_DNSMASQ\" -eq 1 ] && uci set ctrld.main.fix_dnsmasq_confdir='1'
			[ \"\$ENABLE_SVC\" -eq 1 ] && uci set ctrld.main.enabled='1'
			uci commit ctrld
		fi

		if [ \"\$ENABLE_SVC\" -eq 1 ]; then
			/etc/init.d/ctrld enable
			/etc/init.d/ctrld restart
			sleep 2
		fi

		echo '--- installed package ---'
		apk info -e ctrld && apk list --installed ctrld
		echo '--- binary version ---'
		/usr/sbin/ctrld --version 2>&1 || true
		echo '--- service status ---'
		/etc/init.d/ctrld enabled && echo 'ctrld service is ENABLED for boot' || echo 'ctrld service is DISABLED for boot'
		/etc/init.d/ctrld running && echo 'ctrld service is RUNNING' || echo 'ctrld service is STOPPED (check logs with: logread -e ctrld)'
	"
}

# Entrypoint orchestrating argument parsing, router inspection, APK discovery, and remote install.
main() {
	parse_args "$@"
	probe_router
	locate_apk
	install_and_configure_remote
	log "Done!"
}

main "$@"
