include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for WiFi seamless roaming (wifiroam)
LUCI_DESCRIPTION:=Network topology view and 802.11k/v/r seamless roaming management for multi-AP networks
LUCI_DEPENDS:=+luci-base +wifiroam
LUCI_PKGARCH:=all
PKG_LICENSE:=GPL-2.0-or-later

# 主包和中文语言包共用同一个发布号，并与 wifiroam 保持一致；
# 用 scripts/bump-release.sh 同步递增这三个包。
PKG_SRC_VERSION:=24
PKG_PO_VERSION:=24

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
