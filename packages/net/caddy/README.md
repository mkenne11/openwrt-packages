# `caddy` OpenWrt APK Package

> [!WARNING]
> This is a personal OpenWRT package. It has only been tested on router target I use.
> Use at your own risk.
> 

OpenWrt 25.12+ package definition for [Caddy](https://github.com/caddyserver/caddy) (`packages/net/caddy`), a fast, extensible HTTP/1.1, HTTP/2, and HTTP/3 web server and reverse proxy with automatic HTTPS.

This package compiles standard upstream Caddy (`github.com/caddyserver/caddy/v2/cmd/caddy` with standard modules) from Go source using the official OpenWrt `golang-package.mk` framework and bundles native UCI configuration (`/etc/config/caddy`) and a `procd` init script (`/etc/init.d/caddy`).

To reduce binary and package size for router flash storage, the build strips debug symbols (`-s -w`) and compiles with Go build tags `nobadger,nomysql,nopgx`. This excludes the optional BadgerDB, MySQL, and PostgreSQL (`pgx`) database storage drivers pulled in for external-database PKI/ACME CA storage—standard filesystem storage (`/etc/caddy/data`), automatic HTTPS, reverse proxying, and file serving are unaffected.

Unlike pinned packages, `packages/net/caddy/Makefile` does not pin a static upstream version (`PKG_VERSION:=latest`, `PKG_HASH:=skip`); `scripts/build-apk.sh` and CI workflows automatically fetch the latest upstream release from `https://github.com/caddyserver/caddy` before every build. (If compiling standalone via `feeds.conf` without `scripts/build-apk.sh`, pass an explicit `PKG_VERSION=<ver>`.)

See the [repository README](../../../README.md) for feed setup, building, and repository hosting instructions.

---

## Resource Usage

Typical resource footprint for the `aarch64_cortex-a53` OpenWrt 25.12+ build (e.g., MediaTek Filogic / MT7622 routers). Actual runtime usage varies with workload, number of sites/certificates, and Go garbage collector behavior.

| Resource | Typical Usage | Notes |
| :--- | :--- | :--- |
| **Storage (installed binary)** | ~45 MiB uncompressed | `/usr/sbin/caddy` (stripped with `-s -w` and `nobadger,nomysql,nopgx`); ~16–25 MiB on compressed overlays (UBIFS/JFFS2), full ~45 MiB on uncompressed overlays (ext4/F2FS/eMMC) |
| **Memory (RAM)** | ~20–40 MiB idle<br>~40–100+ MiB active | Depends on concurrent connections, TLS/HTTP3 (QUIC) buffers, and Go GC headroom (`GOGC=100` default). **256 MiB+ RAM** recommended |
| **CPU** | ~0–1% idle<br>Low–moderate active | Light reverse proxying uses low single-digit % CPU; scales with TLS handshakes, HTTP/3 (QUIC), and response compression (benefits from ARMv8 crypto extensions where present) |

To check live usage on your router:

```sh
ls -lh /usr/sbin/caddy
df -h /overlay
grep -E 'VmRSS|VmSize' /proc/$(pidof caddy)/status
```

---

## Installation

### From the Hosted APK v3 Feed (Recommended)

After adding this feed's public key and repository URL (see the [root README](../../../README.md)), install directly on your OpenWrt 25.12+ router:

```sh
apk update
apk add caddy
```

## Configuring & Managing `caddy`

The package ships **disabled by default** (`option enabled '0'` in `/etc/config/caddy`), following OpenWrt best practices for network services—installing via `apk add caddy` will not start the daemon until you configure it and set `enabled` to `'1'`.

On installation, `/etc/uci-defaults/99-caddy` seeds `/etc/config/caddy` (from `/usr/share/caddy/caddy.config.default`) and `/etc/caddy/Caddyfile` (from `/usr/share/caddy/Caddyfile.default`) only if they do not already exist—existing config files are never overwritten on install or upgrade.

### Quick Start (Caddyfile Mode)

1. Edit `/etc/caddy/Caddyfile` to define your reverse proxy or site blocks.
2. Validate your configuration and enable the service:

```sh
/etc/init.d/caddy validate
uci set caddy.main.enabled='1'
uci commit caddy
/etc/init.d/caddy enable
/etc/init.d/caddy restart
```

### Native JSON Config Mode

If you prefer Caddy's native JSON format instead of a `Caddyfile`:

```sh
uci set caddy.main.config_file='/etc/caddy/caddy.json'
uci set caddy.main.adapter=''
uci set caddy.main.enabled='1'
uci commit caddy
/etc/init.d/caddy validate
/etc/init.d/caddy restart
```

### UCI Options (`/etc/config/caddy`)

| Option | Default | Description |
| :--- | :--- | :--- |
| `enabled` | `0` | Enable (`1`) or disable (`0`) the service |
| `config_file` | `/etc/caddy/Caddyfile` | Path to Caddy configuration file (`Caddyfile` or JSON) |
| `adapter` | `caddyfile` | Config adapter name (`caddyfile`, or empty `''` for native JSON configs) |
| `data_dir` | `/etc/caddy/data` | Persistent data directory (`XDG_DATA_HOME`) for TLS certificates & ACME state |
| `config_dir` | `/etc/caddy/config` | Persistent config state directory (`XDG_CONFIG_HOME`) for `autosave.json` |
| `env_file` | `''` | Optional environment file (`--envfile`) for secrets or variables |
| `watch` | `0` | Automatically reload when `config_file` changes (`0` or `1`; `--watch`) |
| `environ` | `0` | Log the environment seen by Caddy on startup (`0` or `1`; `--environ`) |
| `resume` | `0` | Prefer last autosaved config over `config_file` on startup (`0` or `1`; `--resume`) |
| `extra_args` | `''` | Additional space-separated CLI flags passed to `caddy run` |

### Service Commands & Logs

```sh
/etc/init.d/caddy validate
/etc/init.d/caddy status
/etc/init.d/caddy restart
logread -e caddy
/usr/sbin/caddy version
```

### OpenWrt `uhttpd` (LuCI) Port 80/443 Coexistence Note

OpenWrt's built-in LuCI web server (`uhttpd`) listens on ports `80` and `443` by default. To avoid port conflicts on first enable, the default `/etc/caddy/Caddyfile` listens on `http://:8080` with `auto_https off`.

Before configuring Caddy to serve automatic HTTPS on ports `80` and `443`:
1. Move `uhttpd` to alternate ports (e.g. `8081`/`8443`, or bind it to `127.0.0.1` only and reverse-proxy LuCI through Caddy) in `/etc/config/uhttpd` and restart `uhttpd`.
2. Remove `auto_https off` from `/etc/caddy/Caddyfile`.
3. Open WAN ports `80`/`443` in `/etc/config/firewall` only if you want public ACME HTTP-01/TLS-ALPN-01 challenges and external access.

### Persistent TLS & ACME Storage Note

OpenWrt mounts `/var` on volatile tmpfs (`/tmp`), so storing certificates there causes Caddy to re-issue certificates after every reboot (risking ACME rate limits). By default, this package sets `XDG_DATA_HOME=/etc/caddy/data` and `XDG_CONFIG_HOME=/etc/caddy/config`, which persist across reboots and `sysupgrade` (via `conffiles`).

If you have USB or external storage mounted and want to reduce router flash writes:

```sh
uci set caddy.main.data_dir='/mnt/storage/caddy/data'
uci set caddy.main.config_dir='/mnt/storage/caddy/config'
uci commit caddy
/etc/init.d/caddy restart
```

### Security Note

`caddy` runs as `root` so it can bind privileged HTTP/HTTPS ports 80 and 443 directly on OpenWrt. The Caddy admin API is bound to `localhost:2019` by default—avoid exposing the admin endpoint to untrusted interfaces.

---

## Upgrading & Uninstalling

### Upgrade

Your `/etc/config/caddy` and `/etc/caddy/` directory are declared in `conffiles` and preserved by `apk` across upgrades and `sysupgrade`:

```sh
apk update
apk upgrade caddy
```

### Uninstall

```sh
/etc/init.d/caddy stop
/etc/init.d/caddy disable
apk del caddy
```
