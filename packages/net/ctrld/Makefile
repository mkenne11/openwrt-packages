# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2026 MJ

# Include OpenWrt buildroot base rules
include $(TOPDIR)/rules.mk

# Package identity and dynamic upstream version (resolved to latest release before build)
PKG_NAME:=ctrld
PKG_VERSION:=latest
PKG_RELEASE:=1

# Upstream source tarball (PKG_VERSION and PKG_HASH are resolved dynamically by scripts/build-apk.sh)
PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://codeload.github.com/Control-D-Inc/ctrld/tar.gz/v$(PKG_VERSION)?
PKG_HASH:=skip

# Maintainer and upstream license metadata
PKG_MAINTAINER:=MJ <12181805+mkenne11@users.noreply.github.com>
PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE

# Host build dependencies and compilation flags
PKG_BUILD_DEPENDS:=golang1.27/host
PKG_BUILD_PARALLEL:=1
PKG_BUILD_FLAGS:=no-mips16

# Go module import path, build target, install path, and version ldflags
GO_PKG:=github.com/Control-D-Inc/ctrld
GO_PKG_BUILD_PKG:=github.com/Control-D-Inc/ctrld/cmd/ctrld
GO_PKG_INSTALL_BIN_PATH:=/usr/sbin
GO_PKG_LDFLAGS_X:=$(GO_PKG)/cmd/cli.version=$(PKG_VERSION)

# Include OpenWrt package and Go build macros
include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

# Allow Go to download a newer toolchain when upstream go.mod requires a
# newer version than OpenWrt's packaged golang1.27/host provides.
GO_PKG_BUILD_VARS += GOTOOLCHAIN=auto

# Package menu classification and runtime dependencies
define Package/ctrld
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=IP Addresses and Names
  TITLE:=Control D multi-protocol DNS forwarding proxy
  URL:=https://github.com/Control-D-Inc/ctrld
  DEPENDS:=$(GO_ARCH_DEPENDS) +ca-bundle
endef

# Human-readable package description
define Package/ctrld/description
  ctrld is a highly configurable, multi-protocol DNS forwarding proxy
  developed by Control D. It supports DNS-over-HTTPS (DoH), DNS-over-TLS
  (DoT), DNS-over-QUIC (DoQ), and DoH3 with native OpenWrt router and
  dnsmasq integration.
endef

# Configuration files and directories preserved across upgrades
define Package/ctrld/conffiles
/etc/config/ctrld
/etc/controld/
endef

# Install binary, default templates, uci-defaults script, and procd init script
define Package/ctrld/install
	$(call GoPackage/Package/Install/Bin,$(1))

	$(INSTALL_DIR) $(1)/etc/controld
	$(INSTALL_DIR) $(1)/usr/share/ctrld
	$(INSTALL_DATA) $(CURDIR)/files/ctrld.toml $(1)/usr/share/ctrld/ctrld.toml.default
	$(INSTALL_DATA) $(CURDIR)/files/ctrld.config $(1)/usr/share/ctrld/ctrld.config.default
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) $(CURDIR)/files/ctrld.uci-defaults $(1)/etc/uci-defaults/99-ctrld
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(CURDIR)/files/ctrld.init $(1)/etc/init.d/ctrld
endef

# Register Go binary and OpenWrt package build targets
$(eval $(call GoBinPackage,ctrld))
$(eval $(call BuildPackage,ctrld))
