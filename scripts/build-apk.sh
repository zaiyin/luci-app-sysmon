#!/bin/sh
# build-apk.sh — rakit .apk luci-app-sysmon (OpenWrt 25.12, apk-tools v3)
# dari files/. Pola sama dengan tunnel-multiwan/scripts/build-apk.sh:
# format .apk v3 (ADB) ditulis scripts/build-apk.go (pustaka
# M0Rf30/pkgformat apk/adb, WritePackage — seperti "apk mkpkg").
# Paket TIDAK ditandatangani; install di router memakai
# "apk add --allow-untrusted --force-non-repository".
#
# Hasil: luci-app-sysmon_1.0.0-3_x86_64.apk
# (nama+versi DI DALAM paket: luci-app-sysmon 1.0.0-r3).
#
# Butuh: tar, sha256sum, go (>=1.23) + akses jaringan sekali untuk
# mengunduh modul Go (di-cache di ~/go/pkg/mod sesudahnya).
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VER=1.0.0
REL=3
ARCH=x86_64
TMP="$(mktemp -d /tmp/sysmon-build-apk.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

APK_OUT="$ROOT/luci-app-sysmon_${VER}-${REL}_${ARCH}.apk"

# --- verifikasi dasar sebelum build ---
for f in \
	files/etc/config/sysmon \
	files/etc/init.d/sysmon \
	files/usr/libexec/sysmon/sysmon-lib.sh \
	files/usr/libexec/sysmon/sysmon-status.sh \
	files/usr/libexec/sysmon/sysmon-snapshot.sh \
	files/usr/share/luci/menu.d/luci-app-sysmon.json \
	files/usr/share/rpcd/acl.d/luci-app-sysmon.json \
	files/www/luci-static/resources/view/sysmon/status.js \
	files/www/luci-static/resources/view/sysmon/settings.js
do
	[ -f "$ROOT/$f" ] || { echo "ERROR: $f tidak ada" >&2; exit 1; }
done
for f in "$ROOT"/files/etc/init.d/sysmon "$ROOT"/files/etc/uci-defaults/99-luci-app-sysmon \
	"$ROOT"/files/usr/libexec/sysmon/*.sh "$0"; do
	sh -n "$f" || { echo "ERROR: sh -n gagal: $f" >&2; exit 1; }
done
echo "OK: sh -n semua skrip shell lolos"
if command -v node >/dev/null 2>&1; then
	for f in "$ROOT"/files/www/luci-static/resources/view/sysmon/*.js; do
		node --check "$f" || { echo "ERROR: node --check gagal: $f" >&2; exit 1; }
	done
	echo "OK: node --check semua JS lolos"
fi
if command -v jq >/dev/null 2>&1; then
	jq -e . "$ROOT/files/usr/share/luci/menu.d/luci-app-sysmon.json" >/dev/null
	jq -e . "$ROOT/files/usr/share/rpcd/acl.d/luci-app-sysmon.json" >/dev/null
	echo "OK: JSON menu + ACL valid"
fi

# --- helper: metadata apk (conffiles/list) untuk satu stage ---
apk_metadata() {
	local stage="$1" pkg="$2" conffiles="$3"
	local metadir="$stage/lib/apk/packages"
	mkdir -p "$metadir"
	(cd "$stage" && find . -type f ! -path './lib/apk/packages/*' | sed 's|^\.|/|' | LC_ALL=C sort) > "$metadir/$pkg.list"
	if [ -n "$conffiles" ]; then
		: > "$metadir/$pkg.conffiles"
		: > "$metadir/$pkg.conffiles_static"
		for cf in $conffiles; do
			printf '%s\n' "$cf" >> "$metadir/$pkg.conffiles"
			rel="${cf#/}"
			if [ -f "$stage/$rel" ]; then
				printf '%s %s\n' "$cf" "$(sha256sum "$stage/$rel" | cut -d' ' -f1)" >> "$metadir/$pkg.conffiles_static"
			fi
		done
	fi
	chmod 0644 "$metadir/$pkg.list" "$metadir/$pkg.conffiles" "$metadir/$pkg.conffiles_static" 2>/dev/null || true
	echo "metadata $pkg: $(wc -l < "$metadir/$pkg.list") file di .list"
}

# --- helper: tulis skrip postinst/prerm ke file temp ---
write_scripts() {
	local dir="$1"
	cat > "$dir/post-install" <<'EOF'
#!/bin/sh
[ -n "$IPKG_INSTROOT" ] || {
	mkdir -p /etc/sysmon
	uci -q batch <<-EOUCI
		delete ucitrack.@sysmon[0]
		add ucitrack sysmon
		set ucitrack.@sysmon[-1].init='sysmon'
		commit ucitrack
	EOUCI
	/etc/init.d/sysmon enable 2>/dev/null
	/etc/init.d/sysmon start 2>/dev/null
	/etc/init.d/rpcd reload 2>/dev/null
	/etc/init.d/uhttpd reload 2>/dev/null
}
exit 0
EOF
	cat > "$dir/pre-deinstall" <<'EOF'
#!/bin/sh
[ -n "$IPKG_INSTROOT" ] || {
	/etc/init.d/sysmon stop 2>/dev/null
	/etc/init.d/sysmon disable 2>/dev/null
	# Cabut persistensi nf_conntrack_acct (nilai runtime tidak diubah).
	rm -f /etc/sysctl.d/99-sysmon.conf
}
exit 0
EOF
	cp "$dir/post-install" "$dir/post-upgrade"
}

# --- Go builder (sekali, modul di-cache) ---
export PATH="$HOME/.local/go/bin:$PATH"
export GOTMPDIR="$HOME/tmp-go-build" TMPDIR="$HOME/tmp-go-build"
mkdir -p "$HOME/tmp-go-build"
GO="${GO:-go}"
command -v "$GO" >/dev/null 2>&1 || { echo "ERROR: 'go' tidak ada di PATH (butuh Go >= 1.23)" >&2; exit 1; }
GOBUILD_DIR="$TMP/gobuild"
mkdir -p "$GOBUILD_DIR"
cp "$ROOT/scripts/build-apk.go" "$GOBUILD_DIR/main.go"
cat > "$GOBUILD_DIR/go.mod" <<'EOF'
module sysmon-build-apk

go 1.23

require github.com/M0Rf30/pkgformat v0.4.3
EOF
(cd "$GOBUILD_DIR" && go mod tidy >/dev/null 2>&1 && go build -o "$TMP/build-apk" .) || { echo "ERROR: build Go builder gagal" >&2; exit 1; }
echo "OK: Go builder siap"

# ================= paket: luci-app-sysmon 1.0.0-r3 =================
STAGE="$TMP/stage"
SCRIPTS="$TMP/scripts"
rm -rf "$STAGE" "$SCRIPTS"
mkdir -p "$STAGE" "$SCRIPTS"
cp -r "$ROOT/files/." "$STAGE/"
chmod 0755 "$STAGE/etc/init.d/sysmon"
chmod 0755 "$STAGE/etc/uci-defaults/99-luci-app-sysmon"
chmod 0755 "$STAGE/usr/libexec/sysmon/"*.sh
find "$STAGE" -type f -name '*.js' -exec chmod 0644 {} +
find "$STAGE" -type f -name '*.json' -exec chmod 0644 {} +
chmod 0644 "$STAGE/etc/config/sysmon"
find "$STAGE" -type d -exec chmod 0755 {} +

apk_metadata "$STAGE" "luci-app-sysmon" "/etc/config/sysmon"
write_scripts "$SCRIPTS"

"$TMP/build-apk" \
	-stage "$STAGE" \
	-out "$APK_OUT" \
	-name "luci-app-sysmon" \
	-version "$VER-r$REL" \
	-arch "$ARCH" \
	-license "GPL-2.0-or-later" \
	-origin "luci-app-sysmon" \
	-url "" \
	-maintainer "Muse <muse@local>" \
	-desc "SysMon — monitor trafik/CPU/RAM simpel, alternatif luci-app-netdata." \
	-depends "luci-base,rpcd,jq" \
	-recommends "" \
	-postinstall "$SCRIPTS/post-install" \
	-predeinstall "$SCRIPTS/pre-deinstall" \
	-postupgrade "$SCRIPTS/post-upgrade"

echo "SELESAI."
ls -la "$APK_OUT"
sha256sum "$APK_OUT"
echo "Isi paket:"
(cd "$STAGE" && find . -type f | sed 's|^\.|/|' | LC_ALL=C sort)
