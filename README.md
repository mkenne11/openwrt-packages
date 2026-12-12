# OpenWrt APK v3 Package Feed

> [!WARNING]
> This is a personal OpenWRT package feed. It has only been tested on router target I use.
> Use at your own risk.
> 

Custom OpenWrt package feed targeting **OpenWrt 25.12 and newer** (using Alpine's **`apk` v3** package manager, `.apk` packages, `packages.adb` repository indexes, and ECDSA NIST P-384 PEM signing keys).

This repository works both as:
1. A **hosted APK v3 binary repository** (published via GitHub Pages) that OpenWrt 25.12+ routers can add directly to `/etc/apk/repositories.d/`.
2. A standard **OpenWrt source feed** (`<category>/<package>/Makefile`) that OpenWrt Buildroot and SDK users can add to `feeds.conf`.

## Available Packages

| Package | Category | Description | Documentation |
| :--- | :--- | :--- | :--- |
| `caddy` | `net` | Fast, extensible HTTP/1.1, HTTP/2 & HTTP/3 web server and reverse proxy with automatic HTTPS, UCI & `procd` integration | [net/caddy/README.md](net/caddy/README.md) |
| `ctrld` | `net` | Control D multi-protocol DNS forwarding proxy (DoH/DoT/DoQ/DoH3) with UCI & `procd` integration | [net/ctrld/README.md](net/ctrld/README.md) |

---

The package feed layout is documented [here](docs/package-feed-layout.md).

## 1. Install Packages on a OpenWrt Router (Hosted APK v3 Feed)

```sh
# 1. Check your router's OpenWrt package architecture (e.g. aarch64_cortex-a53)
. /etc/openwrt_release
ARCH="$DISTRIB_ARCH"
echo "Detected architecture: $ARCH"

# 2. Install the feed's ECDSA P-384 public signing key
mkdir -p /etc/apk/keys
uclient-fetch -qO /etc/apk/keys/custom-feed.pem \
  "https://mkenne11.github.io/openwrt-packages/public-key.pem"

# 3. Register the APK v3 repository index
mkdir -p /etc/apk/repositories.d
echo "https://mkenne11.github.io/openwrt-packages/25.12/${ARCH}/packages.adb" \
  > /etc/apk/repositories.d/custom-feed.list

# 4. Update package indexes and install desired package(s)
apk update
apk add ctrld
# or:
apk add caddy
```

All network services in this feed install **disabled by default** (`option enabled '0'` in `/etc/config/<package>`). See [net/caddy/README.md](net/caddy/README.md) or [net/ctrld/README.md](net/ctrld/README.md) to configure and enable each service.

### Supported Targets & Architecture (CI Matrix)

This feed supports both MediaTek Filogic and MT7622 devices, which share the `aarch64_cortex-a53` OpenWrt package architecture. To avoid duplicate builds for the same architecture, CI compiles once using `mediatek/filogic` as the representative `aarch64_cortex-a53` SDK target (while `mediatek/mt7622` remains supported for local or manual SDK builds):

| OpenWrt Target | OpenWrt Architecture (`DISTRIB_ARCH`) | CI Build Role | Example Devices |
| :--- | :--- | :--- | :--- |
| `mediatek/filogic` | `aarch64_cortex-a53` | Representative CI SDK target | GL.iNet Flint 2 (MT6000), OpenWrt One, Banana Pi BPi-R3/R4, Asus TUF-AX4200 |
| `mediatek/mt7622` | `aarch64_cortex-a53` | Served by shared `aarch64_cortex-a53` feed | Linksys E8450 / Belkin RT3200, Xiaomi Redmi Router AX6S, Banana Pi BPi-R64 |

---

## 2. Use as an OpenWrt Source Feed (`feeds.conf`)

To compile packages directly inside an OpenWrt 25.12+ Buildroot or SDK:

```text
# Add to feeds.conf (pin to openwrt-25.12 branch when available)
src-git custom https://github.com/mkenne11/openwrt-packages.git;openwrt-25.12
```

Then update and install the feed:

```bash
./scripts/feeds update packages custom
./scripts/feeds install -p packages golang
./scripts/feeds install -a -p custom
make menuconfig
```

---

## 3. Build Locally

`scripts/build-apk.sh` downloads and verifies the native OpenWrt 25.12+ SDK, registers this repository via `src-cpy`, compiles selected (or all) feed packages, and writes architecture-indexed APK v3 outputs to `dist/<series>/<arch>/`.

### Prerequisites (Linux / WSL2)

Requires `curl`, `tar`, `zstd`, `make`, `gawk`, `gcc`, `g++`, `git`, `python3`, `libncurses-dev`, and `zlib1g-dev`.

```bash
# Build all feed packages for MediaTek Filogic (auto-signs when keys/private-key.pem exists)
make build TARGET=mediatek/filogic

# If your host has slow/broken IPv6 DNS resolution:
make build TARGET=mediatek/filogic IPV4=1
```

### Build Outputs

Artifacts are written to `dist/<openwrt-series>/<arch>/` (for example, `dist/25.12/aarch64_cortex-a53/`):
- `<pkg>-<version>-r<release>.apk` — OpenWrt 25.12+ APK v3 package
- `packages.adb` — APK v3 repository index covering all built packages
- `SHA256SUMS` — SHA-256 checksums
- `public-key.pem` — ECDSA public key (present when signed)

---

## 4. Publishing the Feed on GitHub

1. **Configure signing secret**: Generate an ECDSA NIST P-384 private key (`openssl ecparam -name secp384r1 -genkey -noout -out keys/private-key.pem`), store its contents in GitHub repository secret **`APK_SIGNING_PRIVATE_KEY`**, and commit only the matching public key at `keys/public-key.pem`. Never commit `keys/private-key.pem`.
2. **Enable GitHub Pages**: In repository **Settings -> Pages**, set **Source** to **GitHub Actions**.
3. **Branching**: Maintain a release branch per OpenWrt series (e.g. `openwrt-25.12`) alongside `main`.
4. **Publish**: Pushing package changes to `main` / `openwrt-*` or triggering **Publish OpenWrt APK v3 Feed** manually automatically resolves the latest GitHub release tag per package (from each package's `PKG_SOURCE_URL`/`URL`, or falls back to pinned `PKG_VERSION`), builds only changed or newly released packages as `<version>-r1`, signs and indexes them, and deploys to GitHub Pages. The daily scheduled run checks each package against the live GitHub Pages feed and skips any package whose `<version>-r1.apk` is already published.
5. **Multi-version retention & overwrite**: Each publish run merges newly built `.apk` files with previously published versions from GitHub Pages, overwriting any existing `<version>-r1.apk` (and superseding any older `-rN` of the same version), keeps the newest **5** versions per package by default (configurable via the `keep_versions` workflow input; `0` = keep all), and re-signs `packages.adb`. On a router, run `apk policy <pkg>` (e.g. `apk policy caddy` or `apk policy ctrld`) to list all retained versions, `apk add <pkg>=<version>-r1` to pin a specific one, or `apk fix --reinstall <pkg>` to refresh an overwritten `<version>-r1` package.

---

## Adding New Packages

1. Create `<category>/<package-name>/Makefile` (e.g. `net/<pkg>/Makefile` or `utils/<pkg>/Makefile`) following [OpenWrt Package Policies](https://openwrt.org/docs/guide-developer/package-policies).
2. Run `make list-packages` and `make check` to verify discovery and syntax.
3. Build locally with `make build TARGET=mediatek/filogic PACKAGE=<package-name>`.
