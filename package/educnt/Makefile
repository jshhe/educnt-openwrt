#
# educnt - 海南大学校园网（深澜 SRUN）自动登录
#
# 本项目是 taffy123d/hainanu-auto-login 的 OpenWrt 重写版本：
#   Upstream: https://github.com/taffy123d/hainanu-auto-login (ISC License)
#
# 纯 ucode + curl 实现，遵循标准 OpenWrt UCI / procd / hotplug 架构。
#
include $(TOPDIR)/rules.mk

PKG_NAME:=educnt
PKG_VERSION:=2.0.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=jshhe

include $(INCLUDE_DIR)/package.mk

define Package/educnt
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Hainan University campus network (SRUN) auto login
  URL:=https://github.com/jshhe/educnt-openwrt
  PKGARCH:=all
  DEPENDS:=+curl +ucode +ucode-mod-fs +ucode-mod-digest +ucode-mod-uci +ucode-mod-ubus
endef

define Package/educnt/description
  海南大学校园网（深澜 SRUN）自动登录 / 保活 / 定时重认证工具。
  纯 ucode + curl 实现，基于标准 OpenWrt UCI / ubus / procd / hotplug，
  支持多 WAN 分别认证与门户源地址分流路由。
endef

define Package/educnt/conffiles
/etc/config/educnt
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/educnt/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) ./files/educnt $(1)/usr/bin/educnt
	$(INSTALL_BIN) ./files/educnt-setup $(1)/usr/bin/educnt-setup

	$(INSTALL_DIR) $(1)/usr/share/educnt
	$(INSTALL_BIN) ./files/educnt.uc $(1)/usr/share/educnt/educnt.uc
	$(INSTALL_BIN) ./files/daemon.sh $(1)/usr/share/educnt/daemon.sh

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/educnt.init $(1)/etc/init.d/educnt

	$(INSTALL_DIR) $(1)/etc/hotplug.d/iface
	$(INSTALL_BIN) ./files/90-educnt $(1)/etc/hotplug.d/iface/90-educnt

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/educnt.config $(1)/etc/config/educnt
endef

define Package/educnt/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	umask 077
	if [ -f /etc/educnt.conf ] && [ ! -L /etc/educnt.conf ] && [ -z "$$(uci -q get educnt.main.username 2>/dev/null)" ]; then
		ucode -e '
			let fs = require("fs");
			let uci = require("uci");
			let st = fs.lstat("/etc/educnt.conf");
			if (!st || st.type != "file") exit(0);
			let raw = fs.readfile("/etc/educnt.conf");
			if (raw == null) exit(0);
			let conf = {};
			let sq = chr(39), dq = chr(34), bs = chr(92);
			for (let line in split(raw, "\n")) {
				line = trim(line);
				if (line == "" || substr(line, 0, 1) == "#") continue;
				let pos = index(line, "=");
				if (pos < 0) continue;
				let k = trim(substr(line, 0, pos));
				let v = trim(substr(line, pos + 1));
				if (length(v) >= 2) {
					let q = substr(v, 0, 1);
					if ((q == sq || q == dq) && substr(v, length(v) - 1, 1) == q) {
						v = substr(v, 1, length(v) - 2);
						if (q == sq) v = replace(v, sq + bs + sq + sq, sq);
					}
				}
				conf[k] = v;
			}
			if (!conf.USERNAME) exit(0);
			let cur = uci.cursor();
			if (!cur.get("educnt", "main")) cur.set("educnt", "main", "educnt");
			cur.set("educnt", "main", "username", conf.USERNAME);
			if (conf.PASSWORD != null) cur.set("educnt", "main", "password", conf.PASSWORD);
			if (conf.PASSWORD) cur.set("educnt", "main", "enabled", "1");
			if (conf.AC_ID) cur.set("educnt", "main", "ac_id", conf.AC_ID);
			if (conf.PORTAL && substr(conf.PORTAL, 0, 8) == "https://") cur.set("educnt", "main", "portal", conf.PORTAL);
			if (conf.DOMAIN != null) cur.set("educnt", "main", "domain", conf.DOMAIN);
			if (conf.TARGETS) {
				let ifaces = [], seen = {};
				for (let item in split(trim(conf.TARGETS), /\s+/)) {
					if (item == "") continue;
					let p = index(item, ":");
					let name = p >= 0 ? substr(item, 0, p) : item;
					if (match(name, /^[A-Za-z0-9][A-Za-z0-9_.-]*$$/) && !seen[name]) {
						seen[name] = true;
						push(ifaces, name);
					}
				}
				if (length(ifaces) > 0) cur.set("educnt", "main", "interface", ifaces);
			}
			cur.commit("educnt");
		' 2>/dev/null && logger -t educnt "Migrated legacy /etc/educnt.conf to /etc/config/educnt"
	fi
	if [ -f /etc/config/educnt ] && [ ! -L /etc/config/educnt ]; then
		chmod 600 /etc/config/educnt 2>/dev/null
		chown root:root /etc/config/educnt 2>/dev/null
	fi
	/etc/init.d/educnt enable
	/etc/init.d/educnt restart 2>/dev/null
}
exit 0
endef

define Package/educnt/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/educnt disable
	/etc/init.d/educnt stop
}
exit 0
endef

$(eval $(call BuildPackage,educnt))
