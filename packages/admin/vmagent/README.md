# `vmagent` OpenWrt APK Package

> [!WARNING]
> This is a personal OpenWRT package. It has only been tested on router target I use.
> Use at your own risk.

OpenWrt 25.12+ package definition for [VictoriaMetrics `vmagent`](https://github.com/VictoriaMetrics/VictoriaMetrics/tree/master/app/vmagent) (`packages/admin/vmagent`), a lightweight metrics collector and remote-write agent.

This package compiles upstream `vmagent` (`github.com/VictoriaMetrics/VictoriaMetrics/app/vmagent`) from Go source using the official OpenWrt `golang-package.mk` framework with debug symbols stripped (`-s -w`) and bundles native UCI configuration (`/etc/config/vmagent`), a default Prometheus scrape template (`/etc/vmagent/scrape.yml`), and a `procd` init script (`/etc/init.d/vmagent`).

Unlike pinned packages, `packages/admin/vmagent/Makefile` does not pin a static upstream version (`PKG_VERSION:=latest`, `PKG_HASH:=skip`); `scripts/build-apk.sh` and CI workflows automatically fetch the latest upstream release from `https://github.com/VictoriaMetrics/VictoriaMetrics` before every build. (If compiling standalone via `feeds.conf` without `scripts/build-apk.sh`, pass an explicit `PKG_VERSION=<ver>`.)

See the [repository README](../../../README.md) for feed setup, building, and repository hosting instructions.

---

## Resource Usage

Typical resource footprint for the `aarch64_cortex-a53` OpenWrt 25.12+ build (e.g., MediaTek Filogic / MT7622 routers). Actual runtime usage varies with scrape target count, active time series, remote-write queue buffering, and Go garbage collector headroom (`vmagent` sets `GOGC=50` by default).

| Resource | Typical Usage | Notes |
| :--- | :--- | :--- |
| **Storage (installed binary)** | ~13.4 MiB uncompressed<br>(~5.3 MiB `.apk`) | `/usr/sbin/vmagent` (stripped with `-s -w`); ~5–8 MiB on compressed overlays (UBIFS/JFFS2), ~13.4 MiB on uncompressed overlays (ext4/F2FS/eMMC) |
| **Memory (RAM)** | ~15–30 MiB idle<br>~30–60+ MiB active | Scales with scraped series and in-memory/tmpfs queue buffers; optionally cap via `memory_allowed_percent`. **256 MiB+ RAM** recommended |
| **CPU** | ~0–1% idle<br>Low active | Light Prometheus scraping and compressed remote-write batching use minimal CPU |

To check live usage on your router:

```sh
ls -lh /usr/sbin/vmagent
df -h /overlay /tmp
grep -E 'VmRSS|VmSize' /proc/$(pidof vmagent)/status
```

---

## Installation

### From the Hosted APK v3 Feed (Recommended)

After adding this feed's public key and repository URL (see the [root README](../../../README.md)), install directly on your OpenWrt 25.12+ router:

```sh
apk update
apk add vmagent
```

## Configuring & Managing `vmagent`

The package ships **disabled by default** (`option enabled '0'` in `/etc/config/vmagent`), following OpenWrt best practices for network services—installing via `apk add vmagent` will not start the daemon until you configure at least one `remote_write_url` and set `enabled` to `'1'`.

On installation, `/etc/uci-defaults/99-vmagent` seeds `/etc/config/vmagent` (from `/usr/share/vmagent/vmagent.config.default`) and `/etc/vmagent/scrape.yml` (from `/usr/share/vmagent/scrape.yml.default`) only if they do not already exist—existing config files are never overwritten on install or upgrade.

### Quick Start

1. Edit `/etc/vmagent/scrape.yml` to add your scrape targets (for example, uncomment the `prometheus-node-exporter-lua` job if installed).
2. Configure at least one remote-write endpoint, validate your scrape config, and enable the service:

```sh
uci add_list vmagent.main.remote_write_url='http://victoriametrics.lan:8428/api/v1/write'
uci set vmagent.main.enabled='1'
uci commit vmagent
/etc/init.d/vmagent validate
/etc/init.d/vmagent enable
/etc/init.d/vmagent restart
```

### UCI Options (`/etc/config/vmagent`)

| Option | Default | Description |
| :--- | :--- | :--- |
| `enabled` | `0` | Enable (`1`) or disable (`0`) the service |
| `user` | `vmagent` | System user to run `vmagent` as (dedicated unprivileged `vmagent` user by default; set to `root` if needed) |
| `http_listen_addr` | `127.0.0.1:8429` | HTTP listen address for `/metrics`, `/targets`, and push endpoints (`-httpListenAddr`) |
| `promscrape_config` | `/etc/vmagent/scrape.yml` | Path to Prometheus-compatible scrape config YAML (`-promscrape.config`) |
| `promscrape_config_check_interval` | `''` | Optional automatic scrape config reload interval, e.g. `1m` (`-promscrape.configCheckInterval`) |
| `remote_write_url` *(list)* | *(none)* | One or more remote-write destination URLs (`-remoteWrite.url`; required when enabled) |
| `tmp_data_path` | `/tmp/vmagent-remotewrite-data` | Persistent queue buffer directory (`-remoteWrite.tmpDataPath`) |
| `max_disk_usage_per_url` | `''` | Optional max buffer size per `remote_write_url`, e.g. `32MB` (`-remoteWrite.maxDiskUsagePerURL`) |
| `disable_on_disk_queue` | `0` | Disable on-disk persistent queue buffering (`0` or `1`; `-remoteWrite.disableOnDiskQueue`) |
| `memory_allowed_percent` | `''` | Optional max system RAM percentage, e.g. `30` (`-memory.allowedPercent`; upstream default `60`) |
| `extra_args` | `''` | Additional space-separated CLI flags passed to `vmagent` (e.g., `-remoteWrite.bearerTokenFile=...`, `-remoteWrite.label=...`) |

### Service Commands & Logs

```sh
/etc/init.d/vmagent validate     # Dry-run check of scrape.yml
/etc/init.d/vmagent hotreload    # Send SIGHUP for zero-downtime scrape config reload
/etc/init.d/vmagent status
/etc/init.d/vmagent restart
logread -e vmagent
/usr/sbin/vmagent -version
```

### Flash Wear & Persistent Queue Storage Note

By default, `tmp_data_path` points to `/tmp/vmagent-remotewrite-data` (volatile tmpfs in RAM) so temporary remote-write queue buffering does not cause unnecessary flash wear on OpenWrt's internal overlay.

- On routers with limited RAM/tmpfs, set `max_disk_usage_per_url` (for example `16MB` or `32MB`) or enable `disable_on_disk_queue='1'` to prevent an unreachable remote endpoint from filling `/tmp`.
- If you have USB or external storage mounted and want buffered metrics to survive reboots:

```sh
uci set vmagent.main.tmp_data_path='/mnt/storage/vmagent-data'
uci commit vmagent
/etc/init.d/vmagent restart
```

### Security & User Note

By default, `vmagent` runs as the dedicated unprivileged `vmagent` system user (created on install via `USERID`) and binds its HTTP interface to loopback only (`127.0.0.1:8429`).

- Secret files referenced via `extra_args` (such as `-remoteWrite.bearerTokenFile` or `-remoteWrite.basicAuth.passwordFile`) should be placed in `/etc/vmagent/` with `root:vmagent` ownership and `0640` permissions so `vmagent` can read them without running as `root`.
- If you ever need to bind privileged ports (`< 1024`) or read root-only files outside `/etc/vmagent/`, you can override `option user 'root'` via UCI.

---

## Upgrading & Uninstalling

### Upgrade

Your `/etc/config/vmagent` and `/etc/vmagent/` directory are declared in `conffiles` and preserved by `apk` across upgrades and `sysupgrade`:

```sh
apk update
apk upgrade vmagent
```

### Uninstall

```sh
/etc/init.d/vmagent stop
/etc/init.d/vmagent disable
apk del vmagent
```
