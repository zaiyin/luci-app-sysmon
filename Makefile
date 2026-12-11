# luci-app-sysmon — OpenWrt package Makefile (untuk build via OpenWrt SDK)
#
# Build .apk yang direkomendasikan: jalankan scripts/build-apk.sh (merakit
# .apk langsung dari files/, tanpa SDK; pola sama dengan tunnel-multiwan).
#
# Monitor simpel pengganti luci-app-netdata: trafik/CPU/RAM real-time +
# pemakaian data harian/7 hari/bulanan per interface. Tanpa netdata,
# tanpa vnstat — hanya /proc + awk + jq + cron snapshot tiap menit.
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-sysmon
PKG_VERSION:=1.0.0
PKG_RELEASE:=3
PKG_LICENSE:=GPL-2.0-or-later
PKG_MAINTAINER:=Muse <muse@local>

# Shell + JS + JSON saja, tanpa kode terkompilasi: satu paket untuk
# semua arsitektur. .ipk (OpenWrt <= 24.10) berarch "all",
# .apk (25.12+) berarch "noarch".
PKG_ARCH:=all
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-sysmon
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=SysMon (monitor trafik/CPU/RAM simpel, alternatif luci-app-netdata)
  DEPENDS:=+luci-base +rpcd +jq
endef

define Package/luci-app-sysmon/description
  Monitor sistem dan trafik yang ringan dan simpel: CPU, RAM, load,
  uptime, rate trafik per interface secara real-time, plus pemakaian
  data hari ini / 7 hari terakhir / bulan ini per interface (dicatat
  snapshot cron tiap menit ke /etc/sysmon/), plus daftar client
  terhubung (DHCP leases + neighbor, MAC acak ditandai) dengan
  kecepatan real-time dan pemakaian data per sesi konek (conntrack
  accounting per IP). Interface yang ditampilkan bisa dipilih di
  Pengaturan. Tanpa netdata dan tanpa vnstat.
endef

define Package/luci-app-sysmon/conffiles
/etc/config/sysmon
endef

define Build/Compile
	# tidak ada kompilasi (aplikasi shell + LuCI JS)
endef

define Package/luci-app-sysmon/install
	$(CP) ./files/* $(1)/
	# Bit executable tidak selalu selamat (mis. upload via GitHub
	# contents API), jadi pastikan eksplisit di sini.
	chmod 0755 $(1)/etc/init.d/sysmon
	chmod 0755 $(1)/etc/uci-defaults/99-luci-app-sysmon
	chmod 0755 $(1)/usr/libexec/sysmon/*.sh
endef

define Package/luci-app-sysmon/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	mkdir -p /etc/sysmon
	# ucitrack: Save & Apply di LuCI me-reload init sysmon.
	uci -q batch <<-EOF
		delete ucitrack.@sysmon[0]
		add ucitrack sysmon
		set ucitrack.@sysmon[-1].init='sysmon'
		commit ucitrack
	EOF
	/etc/init.d/sysmon enable 2>/dev/null
	/etc/init.d/sysmon start 2>/dev/null
	/etc/init.d/rpcd reload 2>/dev/null
	/etc/init.d/uhttpd reload 2>/dev/null
}
exit 0
endef

define Package/luci-app-sysmon/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/sysmon stop 2>/dev/null
	/etc/init.d/sysmon disable 2>/dev/null
	rm -f /etc/sysctl.d/99-sysmon.conf
}
exit 0
endef

$(eval $(call BuildPackage,luci-app-sysmon))
