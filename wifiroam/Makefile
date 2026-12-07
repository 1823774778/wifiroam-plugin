include $(TOPDIR)/rules.mk

PKG_NAME:=wifiroam
PKG_VERSION:=0.1.0
PKG_RELEASE:=48
PKG_LICENSE:=GPL-2.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/wifiroam
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Wireless
  TITLE:=WiFi seamless roaming orchestration daemon (802.11k/v/r)
  DEPENDS:=+libnetfilter-queue +libmnl +libnfnetlink
endef

define Package/wifiroam/description
  Lightweight multi-AP controller/agent daemon for OpenWrt.
  Provides AP discovery, topology aggregation, client tracking and
  centralized 802.11k/v/r seamless roaming configuration with wired
  backhaul support. Managed through luci-app-wifiroam.
  Node.js 22.23.4 is required at runtime; it is not declared as a
  package dependency because the upstream node package is host-only.
endef

define Package/wifiroam/conffiles
/etc/config/wifiroam
/etc/wifiroam/aliases.json
endef

define Build/Compile
	$(TARGET_CC) $(TARGET_CFLAGS) -I$(STAGING_DIR)/usr/include \
		-o $(PKG_BUILD_DIR)/wifiroam-dpi ./src/wifiroam-dpi.c \
		-L$(STAGING_DIR)/usr/lib -lnetfilter_queue -lmnl -lnfnetlink
endef

define Package/wifiroam/install
	$(INSTALL_DIR) $(1)/usr/share/wifiroam/daemon
	$(INSTALL_DIR) $(1)/usr/share/wifiroam/lib
	$(INSTALL_BIN) ./wifiroamd.mjs $(1)/usr/share/wifiroam/wifiroamd.mjs
	$(INSTALL_DATA) ./daemon/*.mjs $(1)/usr/share/wifiroam/daemon/
	$(INSTALL_DATA) ./lib/*.js $(1)/usr/share/wifiroam/lib/
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/wifiroam-dpi $(1)/usr/sbin/wifiroam-dpi
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/wifiroam.init $(1)/etc/init.d/wifiroam
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/wifiroam.config $(1)/etc/config/wifiroam
	$(INSTALL_DIR) $(1)/etc/wifiroam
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
