include $(TOPDIR)/rules.mk

PKG_NAME:=wifiroam
PKG_VERSION:=0.1.0
# 发布号与 luci-app-wifiroam / 中文语言包共用，统一从 1 开始；
# 用 scripts/bump-release.sh 同步递增这三个包。
PKG_RELEASE:=15
PKG_LICENSE:=GPL-2.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/wifiroam
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Wireless
  TITLE:=WiFi seamless roaming orchestration daemon (802.11k/v/r)
  DEPENDS:=+ucode +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-socket +ucode-mod-fs +ucode-mod-uci +ucode-mod-digest +relayd
endef

define Package/wifiroam/description
  Lightweight multi-AP controller/agent daemon for OpenWrt.
  Provides AP discovery, topology aggregation, client tracking and
  centralized 802.11k/v/r seamless roaming configuration with wired
  backhaul support. Managed through luci-app-wifiroam.
endef

define Package/wifiroam/conffiles
/etc/config/wifiroam
/etc/wifiroam/aliases.json
endef

# 纯文件包：没有需要编译的源码。必须显式定义空 Build/Compile，否则
# OpenWrt 会退回默认规则，在 $(PKG_BUILD_DIR) 里执行 make，而本包不带
# Makefile，构建会以 “No targets specified and no makefile found” 失败。
define Build/Compile
endef

define Package/wifiroam/install
	$(INSTALL_DIR) $(1)/usr/share/wifiroam
	$(INSTALL_BIN) ./files/wifiroamd.uc $(1)/usr/share/wifiroam/wifiroamd.uc
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/wifiroam.init $(1)/etc/init.d/wifiroam
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/wifiroam.config $(1)/etc/config/wifiroam
	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/wifiroam.keep $(1)/lib/upgrade/keep.d/wifiroam
endef

define Package/wifiroam/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/wifiroam enable 2>/dev/null
	# 升级场景进程已在跑，start 是空操作会导致旧代码常驻，必须 restart
	/etc/init.d/wifiroam restart 2>/dev/null
}
exit 0
endef

$(eval $(call BuildPackage,wifiroam))
