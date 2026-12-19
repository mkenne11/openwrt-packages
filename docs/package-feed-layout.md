## Repository Layout

Detailed description of the repository layout and the purpose of each file and directory.

```text
.
├── packages/
│   ├── admin/
│   │   └── vmagent/
│   │       ├── Makefile                 # OpenWrt 25.12+ Go package definition (unpinned latest upstream release)
│   │       ├── README.md                # Package-specific usage, queue storage & UCI documentation
│   │       └── files/
│   │           ├── scrape.yml           # Default Prometheus scrape config template (/usr/share/vmagent/scrape.yml.default)
│   │           ├── vmagent.config       # Default UCI config template (/usr/share/vmagent/vmagent.config.default)
│   │           ├── vmagent.init         # OpenWrt procd service script (/etc/init.d/vmagent)
│   │           └── vmagent.uci-defaults # Seeds /etc/config/vmagent & scrape.yml on install if absent (/etc/uci-defaults/99-vmagent)
│   └── net/
│       ├── caddy/
│       │   ├── Makefile               # OpenWrt 25.12+ Go package definition (unpinned latest upstream release)
│       │   ├── README.md              # Package-specific usage, storage, uhttpd coexistence & UCI documentation
│       │   └── files/
│       │       ├── Caddyfile          # Default Caddyfile template (/usr/share/caddy/Caddyfile.default)
│       │       ├── caddy.config       # Default UCI config template (/usr/share/caddy/caddy.config.default)
│       │       ├── caddy.init         # OpenWrt procd service script (/etc/init.d/caddy)
│       │       └── caddy.uci-defaults # Seeds /etc/config/caddy & Caddyfile on install if absent (/etc/uci-defaults/99-caddy)
│       └── ctrld/
│           ├── Makefile               # OpenWrt 25.12+ Go package definition (golang-package.mk)
│           ├── README.md              # Package-specific usage & UCI documentation
│           ├── files/
│           │   ├── ctrld.config       # Default UCI config template (/usr/share/ctrld/ctrld.config.default)
│           │   ├── ctrld.init         # OpenWrt procd service script (/etc/init.d/ctrld)
│           │   ├── ctrld.toml         # Default template (/usr/share/ctrld/ctrld.toml.default)
│           │   └── ctrld.uci-defaults # Seeds /etc/config/ctrld on install if absent (/etc/uci-defaults/99-ctrld)
│           └── scripts/
│               └── update-version.sh  # Pin latest/specific Control-D-Inc/ctrld release + SHA-256
├── keys/
│   └── public-key.pem             # ECDSA P-384 public key for verifying signed APK v3 packages
├── scripts/
│   ├── build-apk.sh               # Build .apk + packages.adb via native OpenWrt SDK
│   ├── common.sh                  # Shared logging, HTTP retry, feed discovery, target mapping & version helpers
│   ├── prepare-matrix.sh          # Resolve OpenWrt versions, targets, changed packages & release tags for CI
│   └── publish-feed.sh            # Stage APKs, merge/prune prior versions, sign packages.adb & render HTML indexes
├── .github/workflows/
│   └── build-publish-packages.yml # Unified CI lint, SDK build, signing & GitHub Pages feed deploy workflow
├── Makefile                       # Convenience wrapper targets
└── LICENSE                        # GPL-2.0-only (packaging definitions & scripts)
```