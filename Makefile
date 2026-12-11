# Default build configuration (override via make VAR=value)
TARGET ?= mediatek/filogic
PACKAGE ?= all
OPENWRT_VERSION ?= $(shell grep -E '^[[:space:]]*OPENWRT_VERSIONS:' .github/workflows/ci.yml | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)
VERSION_MODE ?= latest
PACKAGE_VERSIONS ?=
IPV4 ?=

# Shell scripts validated by `make check`
BASH_SCRIPTS := $(sort $(wildcard scripts/*.sh */*/scripts/*.sh .agents/skills/privacy-secret-audit/scripts/audit-tracked.sh))
INIT_SCRIPTS := $(sort $(wildcard */*/files/*.init))
UCI_DEFAULTS := $(sort $(wildcard */*/files/*.uci-defaults))

.PHONY: help list-packages build update-version check clean

# Display available make targets and usage
help:
	@echo "OpenWrt 25.12+ APK v3 Package Feed Builder"
	@echo "Supported TARGET values: mediatek/filogic (default), mediatek/mt7622"
	@echo ""
	@echo "Targets:"
	@echo "  make list-packages                                      List packages in this OpenWrt feed"
	@echo "  make build [TARGET=mediatek/filogic] [PACKAGE=all]      Build .apk packages via native OpenWrt $(OPENWRT_VERSION) SDK"
	@echo "  make update-version [CTRLD_VERSION=1.5.11]              Pin latest/given ctrld release & SHA-256 in net/ctrld/Makefile"
	@echo "  make check                                              Validate shell syntax, formatting & feed structure"
	@echo "  make clean                                              Remove dist/, public/, and .build/ directories"

# Discover all OpenWrt package directories in this feed
list-packages:
	@find . -mindepth 3 -maxdepth 3 -name Makefile \
		-not -path './.*/*' -not -path './dist/*' -not -path './public/*' \
		-exec grep -lE 'call (BuildPackage|KernelPackage)' {} + \
		| sed -e 's|^\./||' -e 's|/Makefile$$||' | sort

# Build APK v3 packages using the native OpenWrt SDK
build:
	./scripts/build-apk.sh \
		--target "$(TARGET)" \
		--package "$(PACKAGE)" \
		--openwrt-version "$(OPENWRT_VERSION)" \
		--version-mode "$(VERSION_MODE)" \
		$(if $(PACKAGE_VERSIONS),--version "$(PACKAGE_VERSIONS)") \
		$(if $(IPV4),--ipv4)

# Update pinned ctrld version and SHA-256 hash in net/ctrld/Makefile
update-version:
	./net/ctrld/scripts/update-version.sh $(CTRLD_VERSION)

# Validate shell script syntax and run shellcheck when available
check:
	@test -z "$(BASH_SCRIPTS)" || bash -n $(BASH_SCRIPTS)
	@test -z "$(INIT_SCRIPTS) $(UCI_DEFAULTS)" || sh -n $(INIT_SCRIPTS) $(UCI_DEFAULTS)
	@if command -v shellcheck >/dev/null 2>&1; then \
		test -z "$(BASH_SCRIPTS)" || shellcheck $(BASH_SCRIPTS); \
		test -z "$(UCI_DEFAULTS)" || shellcheck -s sh $(UCI_DEFAULTS); \
		test -z "$(INIT_SCRIPTS)" || shellcheck -s sh -e SC2034,SC3043,SC2154 $(INIT_SCRIPTS); \
	fi
	@echo "All syntax checks passed."

# Remove generated build and staging directories
clean:
	rm -rf dist public .build
