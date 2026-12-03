#!/bin/sh
# Standalone POSIX sh installer to run directly on an OpenWrt 25.12+ router.
# Installs ctrld from a local/remote .apk or custom APK repository, then optionally configures UCI and starts the service.
set -eu

# Default CLI configuration
APK_SOURCE=""
REPO_URL=""
PUB_KEY_SRC=""
ALLOW_UNTRUSTED=0
CD_UID=""
CONFIG_PATH=""
FIX_DNSMASQ_CONFDIR=0
ENABLE_SERVICE=0

# Print CLI usage, options, and examples.
usage() {
	cat <<'EOF'
Install and configure ctrld directly on an OpenWrt 25.12+ router using apk.

Usage:
  sh router-install.sh (--apk <path-or-url> | --repo <packages.adb-url>) [options]

Options:
  --apk <path-or-url>       Local path or HTTP(S) URL to ctrld-*.apk
  --repo <url>              Custom APK repository packages.adb URL to register in /etc/apk/repositories.d/ctrld.list
  --pub-key <path-or-url>   ECDSA public key (.pem) to install in /etc/apk/keys/ctrld-custom.pem
  --allow-untrusted         Pass --allow-untrusted to `apk`
  --cd <resolver-id>        Set Control D Resolver ID in UCI, enable & start service
  --config <path>           Set UCI config_file path, enable & start service
  --fix-dnsmasq-confdir     Enable automatic dhcp.@dnsmasq[0].confdir=/tmp/dnsmasq.d helper
  --enable                  Enable and start /etc/init.d/ctrld
                            (disabled by default unless --cd, --config, or --enable is passed)
  -h, --help                Show this help
EOF
}

# Print a prefixed informational message to stdout.
log() {
	printf '[ctrld-router-install] %s\n' "$*"
}

# Print a prefixed error message to stderr and exit with status 1.
die() {
	printf '[ctrld-router-install] ERROR: %s\n' "$*" >&2
	exit 1
}

# Download an HTTP(S) URL or copy a local file to the destination path.
fetch_to() {
	src="$1"
	dst="$2"
	case "$src" in
		http://*|https://*)
			if command -v curl >/dev/null 2>&1; then
				curl -fsSL "$src" -o "$dst"
			elif command -v uclient-fetch >/dev/null 2>&1; then
				uclient-fetch -qO "$dst" "$src"
			elif command -v wget >/dev/null 2>&1; then
				wget -qO "$dst" "$src"
			else
				die "No HTTP client (curl, uclient-fetch, or wget) available to fetch $src"
			fi
			;;
		*)
			[ -f "$src" ] || die "File not found: $src"
			cp -f "$src" "$dst"
			;;
	esac
}

# Execute an apk subcommand, inserting --allow-untrusted when requested.
run_apk() {
	subcmd="$1"
	shift
	if [ "$ALLOW_UNTRUSTED" -eq 1 ]; then
		apk "$subcmd" --allow-untrusted "$@"
	else
		apk "$subcmd" "$@"
	fi
}

# Parse and validate CLI arguments.
parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			--apk)                 APK_SOURCE="${2:?missing value for $1}"; shift 2 ;;
			--repo)                REPO_URL="${2:?missing value for $1}"; shift 2 ;;
			--pub-key)             PUB_KEY_SRC="${2:?missing value for $1}"; shift 2 ;;
			--allow-untrusted)     ALLOW_UNTRUSTED=1; shift ;;
			--cd)                  CD_UID="${2:?missing value for $1}"; ENABLE_SERVICE=1; shift 2 ;;
			--config)              CONFIG_PATH="${2:?missing value for $1}"; ENABLE_SERVICE=1; shift 2 ;;
			--fix-dnsmasq-confdir) FIX_DNSMASQ_CONFDIR=1; shift ;;
			--enable)              ENABLE_SERVICE=1; shift ;;
			-h|--help)             usage; exit 0 ;;
			*)                     die "Unknown option: $1" ;;
		esac
	done

	command -v apk >/dev/null 2>&1 || die "'apk' command not found. This script requires OpenWrt 25.12+."
	if [ -z "$APK_SOURCE" ] && [ -z "$REPO_URL" ]; then
		die "Specify either --apk <path-or-url> or --repo <packages.adb-url> (use --help for usage)"
	fi
}

# Install optional signing key/repo, update APK indexes, and install ctrld.
install_package() {
	if [ -n "$PUB_KEY_SRC" ]; then
		log "Installing public signing key to /etc/apk/keys/ctrld-custom.pem"
		mkdir -p /etc/apk/keys
		fetch_to "$PUB_KEY_SRC" /etc/apk/keys/ctrld-custom.pem
		chmod 0644 /etc/apk/keys/ctrld-custom.pem
	fi

	if [ -n "$REPO_URL" ]; then
		log "Registering repository in /etc/apk/repositories.d/ctrld.list"
		mkdir -p /etc/apk/repositories.d
		printf '%s\n' "$REPO_URL" > /etc/apk/repositories.d/ctrld.list
	fi

	log "Running apk update..."
	run_apk update

	if [ -n "$APK_SOURCE" ]; then
		tmp_apk="/tmp/ctrld-install.apk"
		trap 'rm -f "$tmp_apk"' EXIT
		case "$APK_SOURCE" in
			http://*|https://*)
				log "Downloading ${APK_SOURCE}..."
				fetch_to "$APK_SOURCE" "$tmp_apk"
				target_apk="$tmp_apk"
				;;
			*)
				[ -f "$APK_SOURCE" ] || die "APK file not found: $APK_SOURCE"
				target_apk="$APK_SOURCE"
				;;
		esac
		log "Installing ${target_apk}..."
		run_apk add "$target_apk"
	else
		log "Installing ctrld from configured APK repositories..."
		run_apk add ctrld
	fi
}

# Apply requested UCI settings and optionally enable/start the ctrld service.
configure_service() {
	if [ -n "$CD_UID" ] || [ -n "$CONFIG_PATH" ] || [ "$FIX_DNSMASQ_CONFDIR" -eq 1 ] || [ "$ENABLE_SERVICE" -eq 1 ]; then
		log "Updating UCI configuration (/etc/config/ctrld)..."
		[ -n "$CD_UID" ] && uci set "ctrld.main.cd_uid=${CD_UID}"
		[ -n "$CONFIG_PATH" ] && uci set "ctrld.main.config_file=${CONFIG_PATH}"
		[ "$FIX_DNSMASQ_CONFDIR" -eq 1 ] && uci set ctrld.main.fix_dnsmasq_confdir='1'
		[ "$ENABLE_SERVICE" -eq 1 ] && uci set ctrld.main.enabled='1'
		uci commit ctrld
	fi

	if [ "$ENABLE_SERVICE" -eq 1 ]; then
		log "Enabling and restarting ctrld service..."
		/etc/init.d/ctrld enable
		/etc/init.d/ctrld restart
	fi

	log "Installed version: $(/usr/sbin/ctrld --version 2>&1 || echo unknown)"
	if /etc/init.d/ctrld running; then
		log "ctrld is RUNNING."
	else
		log "ctrld is installed and stopped. Check logs with 'logread -e ctrld' or verify /etc/config/ctrld."
	fi
}

# Entrypoint orchestrating argument parsing, package installation, and service setup.
main() {
	parse_args "$@"
	install_package
	configure_service
}

main "$@"
