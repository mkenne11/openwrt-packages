# `ctrld` OpenWrt APK Package

> [!WARNING]
> This is a personal OpenWRT package. It has only been tested on router target I use.
> Use at your own risk.
> 

OpenWrt 25.12+ package definition for [Control D's `ctrld`](https://github.com/Control-D-Inc/ctrld) multi-protocol DNS forwarding proxy (`packages/net/ctrld`).

This package compiles `ctrld` from upstream Go source using the official OpenWrt `golang-package.mk` framework and bundles native UCI configuration (`/etc/config/ctrld`) and a `procd` init script (`/etc/init.d/ctrld`).

See the [repository README](../../../README.md) for feed setup, building, and repository hosting instructions.

---

## Resource Usage

Typical resource footprint for the `aarch64_cortex-a53` OpenWrt 25.12+ build (e.g., MediaTek Filogic / MT7622 routers). Actual runtime usage varies with DNS query volume, optional caching, and Go garbage collector behavior.

| Resource | Typical Usage | Notes |
| :--- | :--- | :--- |
| **Storage (installed binary)** | ~32 MiB uncompressed | `/usr/sbin/ctrld` (measured ~32.1 MiB for `ctrld` 1.5.13, compiled without `-s -w` stripping); ~16–20 MiB on compressed overlays (UBIFS/JFFS2), full ~32 MiB on uncompressed overlays (ext4/F2FS/eMMC) |
| **Memory (RAM)** | ~15–30 MiB idle<br>~25–60 MiB active | Depends on query rate, in-memory DNS cache size (`cache_size` if enabled), and Go GC headroom. **128–256 MiB+ RAM** recommended |
| **CPU** | < 1% idle<br>< 1–5% active | Very light under typical home/SOHO DNS traffic, with brief spikes during startup self-checks or upstream DoH/DoT/DoQ/DoH3 TLS/QUIC handshakes |

To check live usage on your router:

```sh
ls -lh /usr/sbin/ctrld
df -h /overlay
grep -E 'VmRSS|VmSize' /proc/$(pidof ctrld)/status
```

---

## Installation

### From the Hosted APK v3 Feed (Recommended)

After adding this feed's public key and repository URL (see the [root README](../../../README.md)), install directly on your OpenWrt 25.12+ router:

```sh
apk update
apk add ctrld
```

## Configuring & Managing `ctrld`

The package ships **disabled by default** (`option enabled '0'` in `/etc/config/ctrld`), following OpenWrt best practices for network services—installing via `apk add ctrld` will not start the daemon until you configure it and set `enabled` to `'1'`.

On installation, `/etc/uci-defaults/99-ctrld` seeds `/etc/config/ctrld` (from `/usr/share/ctrld/ctrld.config.default`) and `/etc/controld/ctrld.toml` (from `/usr/share/ctrld/ctrld.toml.default`) only if they do not already exist—existing config files are never overwritten on install or upgrade.

### Control D Mode (`--cd`)

```sh
uci set ctrld.main.cd_uid='YOUR_RESOLVER_ID'
uci set ctrld.main.enabled='1'
uci commit ctrld
/etc/init.d/ctrld enable
/etc/init.d/ctrld restart
```

### Custom TOML Config Mode (`/etc/controld/ctrld.toml`)

Edit `/etc/controld/ctrld.toml`, then run:

```sh
uci set ctrld.main.cd_uid=''
uci set ctrld.main.config_file='/etc/controld/ctrld.toml'
uci set ctrld.main.enabled='1'
uci commit ctrld
/etc/init.d/ctrld enable
/etc/init.d/ctrld restart
```

### UCI Options (`/etc/config/ctrld`)

| Option | Default | Description |
| :--- | :--- | :--- |
| `enabled` | `0` | Enable (`1`) or disable (`0`) the service |
| `cd_uid` | `''` | Control D Resolver ID for API auto-configuration |
| `config_file` | `/etc/controld/ctrld.toml` | Path to local TOML configuration file |
| `homedir` | `/etc/controld` | Directory for `ctrld` runtime state |
| `iface` | `auto` | Interface for router/`dnsmasq` integration (`auto`, `br-lan`, or empty) |
| `verbose` | `0` | Log verbosity: `0` (default), `1` (`-v`), `2` (`-vv`) |
| `skip_self_checks` | `0` | Bypass startup self-check DNS queries (`0` or `1`) |
| `fix_dnsmasq_confdir` | `0` | Opt-in helper to set `dhcp.@dnsmasq[0].confdir='/tmp/dnsmasq.d'` when unset |
| `extra_args` | `''` | Additional space-separated CLI flags passed to `ctrld run` |

### Service Commands & Logs

```sh
/etc/init.d/ctrld status
/etc/init.d/ctrld restart
logread -e ctrld
/usr/sbin/ctrld --version
```

### OpenWrt 25.12 `dnsmasq` `confdir` Compatibility Note

OpenWrt 24.10+ and 25.12 default `dnsmasq` to per-instance config directories (`/tmp/dnsmasq.<cfg>.d`), whereas `ctrld` expects `/tmp/dnsmasq.d/ctrld.conf` when configuring `dnsmasq` automatically.

To avoid modifying another service's UCI configuration unexpectedly, `option fix_dnsmasq_confdir` defaults to `'0'`. To opt in:

```sh
uci set ctrld.main.fix_dnsmasq_confdir='1'
uci commit ctrld
/etc/init.d/ctrld restart
```

### Security Note

`ctrld` runs as `root` because it binds privileged DNS port 53 and integrates with OpenWrt's `dnsmasq` configuration (`/tmp/dnsmasq.d`).

---

## Upgrading & Uninstalling

### Upgrade

Your `/etc/config/ctrld` and `/etc/controld/` directory are declared in `conffiles` and preserved by `apk` across upgrades and `sysupgrade`:

```sh
apk update
apk upgrade ctrld
```

### Uninstall

```sh
/etc/init.d/ctrld stop
/etc/init.d/ctrld disable
apk del ctrld
```

If you enabled `fix_dnsmasq_confdir` and want to revert `dnsmasq` to OpenWrt's default:

```sh
uci -q delete dhcp.@dnsmasq[0].confdir
uci commit dhcp
/etc/init.d/dnsmasq reload
```
