## Repository Layout

Detailed description of the repository layout and the purpose of each file and directory.

```text
.
├── net/
│   ├── caddy/
│   │   ├── Makefile               # OpenWrt 25.12+ Go package definition (unpinned latest upstream release)
│   │   ├── README.md              # Package-specific usage, storage, uhttpd coexistence & UCI documentation
│   │   └── files/
│   │       ├── Caddyfile          # Default Caddyfile template (/usr/share/caddy/Caddyfile.default)
│   │       ├── caddy.config       # Default UCI config template (/usr/share/caddy/caddy.config.default)
│   │       ├── caddy.init         # OpenWrt procd service script (/etc/init.d/caddy)
│   │       └── caddy.uci-defaults # Seeds /etc/config/caddy & Caddyfile on install if absent (/etc/uci-defaults/99-caddy)
│   └── ctrld/
│       ├── Makefile               # OpenWrt 25.12+ Go package definition (golang-package.mk)
│       ├── README.md              # Package-specific usage & UCI documentation
│       ├── files/
│       │   ├── ctrld.config       # Default UCI config template (/usr/share/ctrld/ctrld.config.default)
│       │   ├── ctrld.init         # OpenWrt procd service script (/etc/init.d/ctrld)
│       │   ├── ctrld.toml         # Default template (/usr/share/ctrld/ctrld.toml.default)
│       │   └── ctrld.uci-defaults # Seeds /etc/config/ctrld on install if absent (/etc/uci-defaults/99-ctrld)
│       └── scripts/
│           └── update-version.sh  # Pin latest/specific Control-D-Inc/ctrld release + SHA-256
├── keys/
│   └── public-key.pem             # ECDSA P-384 public key for verifying signed APK v3 packages
├── scripts/
│   ├── build-apk.sh               # Build .apk + packages.adb via native OpenWrt SDK
│   └── publish-feed.sh            # Stage APKs, merge/prune prior versions, sign packages.adb & render HTML indexes
├── .github/workflows/
│   ├── build-packages.yml         # Reusable native OpenWrt SDK build, sign & verify workflow
│   ├── ci.yml                     # PR/push syntax, lint, hygiene & changed-package compile checks
│   └── publish-feed.yml           # Incremental multi-package build, signing & GitHub Pages feed deploy
├── Makefile                       # Convenience wrapper targets
└── LICENSE                        # GPL-2.0-only (packaging definitions & scripts)
```