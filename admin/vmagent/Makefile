# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2026 MJ

# Include OpenWrt buildroot base rules
include $(TOPDIR)/rules.mk

# Package identity and dynamic upstream version (resolved to latest release before build)
PKG_NAME:=vmagent
PKG_VERSION:=latest
PKG_RELEASE:=1

# Upstream source tarball (PKG_VERSION and PKG_HASH are resolved dynamically by scripts/build-apk.sh)
PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://codeload.github.com/VictoriaMetrics/VictoriaMetrics/tar.gz/v$(PKG_VERSION)?
PKG_HASH:=skip
PKG_BUILD_DIR:=$(BUILD_DIR)/VictoriaMetrics-$(PKG_VERSION)

# Maintainer and upstream license metadata
PKG_MAINTAINER:=MJ <12181805+mkenne11@users.noreply.github.com>
PKG_LICENSE:=Apache-2.0
PKG_LICENSE_FILES:=LICENSE

# Host build dependencies and compilation flags
PKG_BUILD_DEPENDS:=golang1.27/host
PKG_BUILD_PARALLEL:=1
PKG_BUILD_FLAGS:=no-mips16

# Go module import path, build target, embedded assets, install path, and version ldflags
GO_PKG:=github.com/VictoriaMetrics/VictoriaMetrics
GO_PKG_BUILD_PKG:=github.com/VictoriaMetrics/VictoriaMetrics/app/vmagent
GO_PKG_INSTALL_BIN_PATH:=/usr/sbin
GO_PKG_INSTALL_EXTRA:=favicon\.ico bootstrap\.min\.css vendor/modules\.txt
GO_PKG_LDFLAGS:=-s -w
GO_PKG_LDFLAGS_X:=$(GO_PKG)/lib/buildinfo.Version=vmagent-v$(PKG_VERSION)

# Include OpenWrt package and Go build macros
include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

# Allow Go to download a newer toolchain when upstream go.mod requires a
# newer version than OpenWrt's packaged golang1.27/host provides.
GO_PKG_BUILD_VARS += GOTOOLCHAIN=auto

# Package menu classification, runtime dependencies, and dedicated unprivileged user
define Package/vmagent
  SECTION:=admin
  CATEGORY:=Administration
  TITLE:=Tiny but mighty metrics collector and remote-write agent
  URL:=https://github.com/VictoriaMetrics/VictoriaMetrics
  DEPENDS:=$(GO_ARCH_DEPENDS) +ca-bundle
  USERID:=vmagent:vmagent
endef

# Human-readable package description
define Package/vmagent/description
  vmagent is a lightweight metrics agent from VictoriaMetrics that scrapes
  Prometheus-compatible targets, accepts metrics over multiple ingestion
  protocols, optionally relabels or filters them, and forwards them to
  VictoriaMetrics or any Prometheus-compatible remote-write endpoint with
  local disk buffering and native OpenWrt UCI and procd integration.
endef

# Configuration files and directories preserved across upgrades
define Package/vmagent/conffiles
/etc/config/vmagent
/etc/vmagent/
endef

# Install binary, default templates, uci-defaults script, and procd init script
define Package/vmagent/install
	$(call GoPackage/Package/Install/Bin,$(1))

	$(INSTALL_DIR) $(1)/etc/vmagent
	$(INSTALL_DIR) $(1)/usr/share/vmagent
	$(INSTALL_DATA) $(CURDIR)/files/scrape.yml $(1)/usr/share/vmagent/scrape.yml.default
	$(INSTALL_DATA) $(CURDIR)/files/vmagent.config $(1)/usr/share/vmagent/vmagent.config.default
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) $(CURDIR)/files/vmagent.uci-defaults $(1)/etc/uci-defaults/99-vmagent
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(CURDIR)/files/vmagent.init $(1)/etc/init.d/vmagent
endef

# Register Go binary and OpenWrt package build targets
$(eval $(call GoBinPackage,vmagent))
$(eval $(call BuildPackage,vmagent))
