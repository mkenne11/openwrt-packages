# Default build configuration (override via make VAR=value; defaults read from scripts/common.sh)
TARGET ?= $(shell sed -nE 's/^DEFAULT_TARGET="([^"]+)"/\1/p' scripts/common.sh)
PACKAGE ?= all
OPENWRT_VERSION ?= $(shell sed -nE 's/^DEFAULT_OPENWRT_VERSION="([^"]+)"/\1/p' scripts/common.sh)
PACKAGE_VERSIONS ?=
IPV4 ?=

# Shell scripts validated by `make check`
BASH_SCRIPTS := $(sort $(wildcard scripts/*.sh packages/*/*/scripts/*.sh .agents/skills/privacy-secret-audit/scripts/audit-tracked.sh))
INIT_SCRIPTS := $(sort $(wildcard packages/*/*/files/*.init))
UCI_DEFAULTS := $(sort $(wildcard packages/*/*/files/*.uci-defaults))

.PHONY: help list-packages build check clean

# Display available make targets and usage
help:
	@echo "OpenWrt 25.12+ APK v3 Package Feed Builder"
	@echo "Supported TARGET values: mediatek/filogic (default), mediatek/mt7622"
	@echo ""
	@echo "Targets:"
	@echo "  make list-packages                                      List packages in this OpenWrt feed"
	@echo "  make build [TARGET=mediatek/filogic] [PACKAGE=all]      Build .apk packages via native OpenWrt $(OPENWRT_VERSION) SDK"
	@echo "  make check                                              Validate shell syntax, shellcheck & feed hygiene"
	@echo "  make clean                                              Remove dist/, public/, and .build/ directories"

# Discover all OpenWrt package directories in this feed
list-packages:
	@find packages -mindepth 3 -maxdepth 3 -name Makefile \
		-exec grep -lE 'call (BuildPackage|KernelPackage)' {} + \
		| sed -e 's|/Makefile$$||' | sort

# Build APK v3 packages using the native OpenWrt SDK
build:
	./scripts/build-apk.sh \
		--target "$(TARGET)" \
		--package "$(PACKAGE)" \
		--openwrt-version "$(OPENWRT_VERSION)" \
		$(if $(PACKAGE_VERSIONS),--version "$(PACKAGE_VERSIONS)") \
		$(if $(IPV4),--ipv4)

# Validate shell syntax, run shellcheck when available, and enforce feed hygiene
check:
	@test -z "$(BASH_SCRIPTS)" || bash -n $(BASH_SCRIPTS)
	@test -z "$(INIT_SCRIPTS) $(UCI_DEFAULTS)" || sh -n $(INIT_SCRIPTS) $(UCI_DEFAULTS)
	@if command -v shellcheck >/dev/null 2>&1; then \
		test -z "$(BASH_SCRIPTS)" || shellcheck -x $(BASH_SCRIPTS); \
		test -z "$(UCI_DEFAULTS)" || shellcheck -s sh $(UCI_DEFAULTS); \
		test -z "$(INIT_SCRIPTS)" || shellcheck -s sh -e SC2034,SC3043,SC2154 $(INIT_SCRIPTS); \
	fi
	@set -e; \
	pkgs="$$($(MAKE) -s list-packages)"; \
	test -n "$$pkgs" || { echo "ERROR: No feed packages discovered" >&2; exit 1; }; \
	if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && git ls-files -- '*private-key*.pem' | grep -q .; then \
		echo "ERROR: Tracked private key file detected in repository!" >&2; \
		exit 1; \
	fi; \
	for pkg in $$pkgs; do \
		mk="$${pkg}/Makefile"; \
		grep -q 'SPDX-License-Identifier:' "$$mk" || { echo "ERROR: Missing SPDX header in $${mk}" >&2; exit 1; }; \
		grep -qE '^PKG_(HASH|MIRROR_HASH):=' "$$mk" || { echo "ERROR: Missing PKG_HASH/PKG_MIRROR_HASH in $${mk}" >&2; exit 1; }; \
	done
	@echo "All syntax and feed hygiene checks passed."

# Remove generated build and staging directories
clean:
	rm -rf dist public .build
