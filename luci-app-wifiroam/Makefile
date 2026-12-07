include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for WiFi seamless roaming (wifiroam)
LUCI_DESCRIPTION:=Network topology view and 802.11k/v/r seamless roaming management for multi-AP networks
LUCI_DEPENDS:=+luci-base +wifiroam
LUCI_PKGARCH:=all
PKG_LICENSE:=GPL-2.0-or-later

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
