TARGET ?= mediatek/filogic
PACKAGE ?= all
OPENWRT_VERSION ?= $(shell grep -E '^[[:space:]]*OPENWRT_VERSIONS:' .github/workflows/ci.yml | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)
CTRLD_VERSION ?=
IPV4 ?=

.PHONY: help list-packages build update-version check clean

help:
	@echo "OpenWrt 25.12+ APK v3 Package Feed Builder"
	@echo "Supported TARGET values: mediatek/filogic (default), mediatek/mt7622"
	@echo ""
	@echo "Targets:"
	@echo "  make list-packages                         List packages in this OpenWrt feed"
	@echo "  make build [TARGET=mediatek/filogic]       Build .apk packages using native OpenWrt $(OPENWRT_VERSION) SDK (auto-signs via keys/)"
	@echo "  make update-version [CTRLD_VERSION=1.5.11] Pin latest/given ctrld release & SHA-256 in net/ctrld/Makefile"
	@echo "  make check                                 Validate shell syntax, formatting & feed structure"
	@echo "  make clean                                 Remove dist/, public/, and .build/ directories"

list-packages:
	@find . -mindepth 3 -maxdepth 3 -name Makefile \
		-not -path './.*/*' -not -path './dist/*' -not -path './public/*' \
		-exec grep -lE 'call (BuildPackage|KernelPackage)' {} + \
		| sed -e 's|^\./||' -e 's|/Makefile$$||' | sort

build:
	./scripts/build-apk.sh \
		--target "$(TARGET)" \
		--package "$(PACKAGE)" \
		--openwrt-version "$(OPENWRT_VERSION)" \
		$(if $(CTRLD_VERSION),--ctrld-version "$(CTRLD_VERSION)") \
		$(if $(IPV4),--ipv4)

update-version:
	./net/ctrld/scripts/update-version.sh $(CTRLD_VERSION)

check:
	bash -n scripts/build-apk.sh scripts/publish-feed.sh net/ctrld/scripts/update-version.sh .agents/skills/privacy-secret-audit/scripts/audit-tracked.sh
	sh -n net/ctrld/files/ctrld.init net/ctrld/files/ctrld.uci-defaults
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck scripts/build-apk.sh scripts/publish-feed.sh net/ctrld/scripts/update-version.sh .agents/skills/privacy-secret-audit/scripts/audit-tracked.sh; \
		shellcheck -s sh net/ctrld/files/ctrld.uci-defaults; \
		shellcheck -s sh -e SC2034,SC3043,SC2154 net/ctrld/files/ctrld.init; \
	fi
	@echo "All syntax checks passed."

clean:
	rm -rf dist public .build
