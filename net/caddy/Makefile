# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2026 MJ

# Include OpenWrt buildroot base rules
include $(TOPDIR)/rules.mk

# Package identity and dynamic upstream version (resolved to latest release before build)
PKG_NAME:=caddy
PKG_VERSION:=latest
PKG_RELEASE:=1

# Upstream source tarball (PKG_VERSION and PKG_HASH are resolved dynamically by scripts/build-apk.sh)
PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://codeload.github.com/caddyserver/caddy/tar.gz/v$(PKG_VERSION)?
PKG_HASH:=skip

# Maintainer and upstream license metadata
PKG_MAINTAINER:=MJ <12181805+mkenne11@users.noreply.github.com>
PKG_LICENSE:=Apache-2.0
PKG_LICENSE_FILES:=LICENSE

# Host build dependencies and compilation flags
PKG_BUILD_DEPENDS:=golang1.27/host
PKG_BUILD_PARALLEL:=1
PKG_BUILD_FLAGS:=no-mips16

# Go module import path, build target, embedded assets, install path, and version ldflags
GO_PKG:=github.com/caddyserver/caddy/v2
GO_PKG_BUILD_PKG:=github.com/caddyserver/caddy/v2/cmd/caddy
GO_PKG_INSTALL_BIN_PATH:=/usr/sbin
GO_PKG_INSTALL_EXTRA:=browse\.html
GO_PKG_TAGS:=nobadger,nomysql,nopgx
GO_PKG_LDFLAGS:=-s -w
GO_PKG_LDFLAGS_X:=$(GO_PKG).CustomVersion=v$(PKG_VERSION)

# Include OpenWrt package and Go build macros
include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

# Allow Go to download a newer toolchain when upstream go.mod requires a
# newer version than OpenWrt's packaged golang1.27/host provides.
GO_PKG_BUILD_VARS += GOTOOLCHAIN=auto

# Package menu classification and runtime dependencies
define Package/caddy
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Web Servers/Proxies
  TITLE:=Fast, extensible HTTP/1.1, HTTP/2 & HTTP/3 web server and reverse proxy
  URL:=https://github.com/caddyserver/caddy
  DEPENDS:=$(GO_ARCH_DEPENDS) +ca-bundle
endef

# Human-readable package description
define Package/caddy/description
  Caddy is a powerful, extensible web server and reverse proxy written in Go
  with automatic HTTPS (ACME / Let's Encrypt and ZeroSSL), HTTP/1.1, HTTP/2,
  and HTTP/3 support, plus native OpenWrt UCI and procd integration.
endef

# Configuration files and directories preserved across upgrades
define Package/caddy/conffiles
/etc/config/caddy
/etc/caddy/
endef

# Install binary, default templates, uci-defaults script, and procd init script
define Package/caddy/install
	$(call GoPackage/Package/Install/Bin,$(1))

	$(INSTALL_DIR) $(1)/etc/caddy
	$(INSTALL_DIR) $(1)/usr/share/caddy
	$(INSTALL_DATA) $(CURDIR)/files/Caddyfile $(1)/usr/share/caddy/Caddyfile.default
	$(INSTALL_DATA) $(CURDIR)/files/caddy.config $(1)/usr/share/caddy/caddy.config.default
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) $(CURDIR)/files/caddy.uci-defaults $(1)/etc/uci-defaults/99-caddy
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(CURDIR)/files/caddy.init $(1)/etc/init.d/caddy
endef

# Register Go binary and OpenWrt package build targets
$(eval $(call GoBinPackage,caddy))
$(eval $(call BuildPackage,caddy))
