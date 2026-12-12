include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-educnt
PKG_VERSION:=2.0.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=jshhe

LUCI_TITLE:=LuCI support for educnt (Campus Auth)
LUCI_DESCRIPTION:=Web interface and setup wizard for educnt campus network (SRUN) authentication and keepalive.
LUCI_DEPENDS:=+luci-base +educnt
LUCI_PKGARCH:=all
LUCI_URL:=https://github.com/jshhe/educnt-openwrt
LUCI_MAINTAINER:=jshhe

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
