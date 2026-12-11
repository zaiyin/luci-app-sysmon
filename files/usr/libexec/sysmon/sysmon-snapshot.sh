#!/bin/sh
# sysmon-snapshot.sh — catat pemakaian data per interface ke bucket harian.
# Dijalankan cron tiap menit oleh /etc/init.d/sysmon.
#
# Cara kerja:
#   - Baca counter rx/tx tiap interface dari /proc/net/dev.
#   - Delta = counter sekarang - counter terakhir yang tersimpan.
#   - Counter reset (sekarang < terakhir, mis. reboot / interface dibuat
#     ulang): delta = counter sekarang (aproksimasi; trafik sebelum reset
#     pada menit itu hilang, tidak dihitung dobel).
#   - Run pertama untuk satu interface: delta = 0 (jadikan baseline saja,
#     supaya seluruh trafik sejak boot tidak masuk ke hari ini).
#   - Delta ditambahkan ke bucket tanggal hari ini di usage.tsv.
#   - Retensi: 62 bucket tanggal terakhir; yang lebih tua dibuang.
#
# File store (persisten, selamat reboot):
#   /etc/sysmon/usage.tsv : "YYYY-MM-DD iface rx_bytes tx_bytes"
#   /etc/sysmon/last.tsv  : "iface rx_bytes tx_bytes"

_DIR="$(dirname "$0")"
. "$_DIR/sysmon-lib.sh"

sysmon_enabled || exit 0

mkdir -p "$SYSMON_STORE_DIR" 2>/dev/null || exit 0
touch "$SYSMON_USAGE_FILE" "$SYSMON_LAST_FILE" 2>/dev/null || exit 0

# Kunci sederhana supaya dua run cron tidak tumpang tindih.
_LOCK="$SYSMON_STORE_DIR/.snapshot.lock"
if ! mkdir "$_LOCK" 2>/dev/null; then
	exit 0
fi
trap 'rmdir "$_LOCK" 2>/dev/null' EXIT INT TERM

_TODAY="$(sysmon_today)"
_TMP="$(mktemp -d /tmp/sysmon-snap.XXXXXX)" || exit 0
trap 'rm -rf "$_TMP"; rmdir "$_LOCK" 2>/dev/null' EXIT INT TERM

sysmon_read_netdev > "$_TMP/current.txt"

{
	echo "__LAST__"
	cat "$SYSMON_LAST_FILE"
	echo "__USAGE__"
	cat "$SYSMON_USAGE_FILE"
	echo "__CUR__"
	cat "$_TMP/current.txt"
} | awk -v today="$_TODAY" \
	-v usage_out="$_TMP/usage.new" -v last_out="$_TMP/last.new" '
	$0 == "__LAST__"  { state = 1; next }
	$0 == "__USAGE__" { state = 2; next }
	$0 == "__CUR__"   { state = 3; next }
	state == 1 && NF >= 3 { last_rx[$1] = $2; last_tx[$1] = $3; seen[$1] = 1; next }
	state == 2 && NF >= 4 {
		key = $1 SUBSEP $2
		usage_rx[key] = $3; usage_tx[key] = $4
		dates[$1] = 1; ifaces[$2] = 1
		next
	}
	state == 3 && NF >= 3 {
		iface = $1
		if (iface == "lo") next
		rx = $2; tx = $3
		if (iface in seen) {
			drx = (rx >= last_rx[iface]) ? rx - last_rx[iface] : rx
			dtx = (tx >= last_tx[iface]) ? tx - last_tx[iface] : tx
		} else {
			drx = 0; dtx = 0
		}
		key = today SUBSEP iface
		usage_rx[key] += drx; usage_tx[key] += dtx
		dates[today] = 1; ifaces[iface] = 1
		printf "%s %.0f %.0f\n", iface, rx, tx > last_out
		next
	}
	END {
		for (d in dates)
			for (i in ifaces) {
				key = d SUBSEP i
				if (key in usage_rx)
					printf "%s %s %.0f %.0f\n", d, i, usage_rx[key], usage_tx[key] > usage_out
			}
	}
'
[ -f "$_TMP/usage.new" ] || : > "$_TMP/usage.new"
[ -f "$_TMP/last.new" ] || : > "$_TMP/last.new"

# Urutkan, lalu simpan hanya 62 tanggal terakhir.
LC_ALL=C sort -k1,1 -k2,2 "$_TMP/usage.new" > "$_TMP/usage.sorted"
cut -d' ' -f1 "$_TMP/usage.sorted" | LC_ALL=C sort -u | tail -n 62 > "$_TMP/keep-dates.txt"
if [ -s "$_TMP/keep-dates.txt" ]; then
	awk 'NR == FNR { keep[$1] = 1; next } keep[$1]' \
		"$_TMP/keep-dates.txt" "$_TMP/usage.sorted" > "$_TMP/usage.pruned"
else
	: > "$_TMP/usage.pruned"
fi

mv "$_TMP/usage.pruned" "$SYSMON_USAGE_FILE.tmp" && mv "$SYSMON_USAGE_FILE.tmp" "$SYSMON_USAGE_FILE"
LC_ALL=C sort -k1,1 "$_TMP/last.new" > "$_TMP/last.sorted"
mv "$_TMP/last.sorted" "$SYSMON_LAST_FILE.tmp" && mv "$SYSMON_LAST_FILE.tmp" "$SYSMON_LAST_FILE"

# --- Sesi client: pemakaian data sejak konek sampai putus -------------------
# State per MAC di clients.tsv:
#   mac ip session_start last_seen sess_down sess_up last_sum_down last_sum_up
# Client terlihat = ada di gabungan leases+neighbor (sysmon_clients_tsv).
# Client baru: sesi mulai sekarang, total 0, baseline = jumlah conntrack
# saat ini (byte flow yang sudah jalan sebelum terlihat tidak dihitung).
# Client lama: total += delta positif jumlah conntrack per IP-nya
# (jumlah turun = flow kedaluwarsa -> delta 0, baseline diulang; lihat
# catatan di sysmon-lib.sh). Tidak terlihat > 10 menit -> sesi berakhir,
# state dibuang; kemunculan berikutnya = sesi baru. MAC acak yang
# berputar = MAC baru = sesi baru.
# acct mati: last_sum disimpan -1 (sentinel) supaya saat acct menyala
# lagi run pertama hanya baseline, bukan delta raksasa.
# Init script menghapus clients.tsv saat boot (counter conntrack reset
# saat reboot, sesi lama tidak bermakna).

_NOW="$(sysmon_now_epoch)"
sysmon_clients_tsv > "$_TMP/clients-now.tsv"
_CLIENT_IPS="$(cut -f1 "$_TMP/clients-now.tsv" | tr '\n' ' ')"
sysmon_conntrack_sums "$_CLIENT_IPS" > "$_TMP/sums.tsv"
[ -f "$SYSMON_CLIENTS_FILE" ] || : > "$SYSMON_CLIENTS_FILE"

{
	echo "__SUMS__";    cat "$_TMP/sums.tsv"
	echo "__STATE__";   cat "$SYSMON_CLIENTS_FILE"
	echo "__CLIENTS__"; cat "$_TMP/clients-now.tsv"
} | awk -v now="$_NOW" -v threshold=600 '
	BEGIN { FS = "\t"; acct = 0 }
	$0 == "__SUMS__"    { state = 1; next }
	$0 == "__STATE__"   { state = 2; next }
	$0 == "__CLIENTS__" { state = 3; next }
	state == 1 && $1 == "acct" { acct = $2; next }
	state == 1 && NF >= 3 { sum_down[$1] = $2; sum_up[$1] = $3; next }
	state == 2 && NF >= 8 {
		s_ip[$1] = $2; s_start[$1] = $3; s_seen[$1] = $4
		s_down[$1] = $5; s_up[$1] = $6
		s_ldown[$1] = $7; s_lup[$1] = $8
		next
	}
	state == 3 && NF >= 2 {
		ip = $1; mac = $2
		cur_down = (ip in sum_down) ? sum_down[ip] : 0
		cur_up = (ip in sum_up) ? sum_up[ip] : 0
		if (mac in s_start) {
			if (acct && s_ldown[mac] >= 0) {
				if (cur_down > s_ldown[mac]) s_down[mac] += cur_down - s_ldown[mac]
				if (cur_up > s_lup[mac]) s_up[mac] += cur_up - s_lup[mac]
			}
			s_ip[mac] = ip
			s_seen[mac] = now
			s_ldown[mac] = acct ? cur_down : -1
			s_lup[mac] = acct ? cur_up : -1
		} else {
			s_ip[mac] = ip
			s_start[mac] = now
			s_seen[mac] = now
			s_down[mac] = 0; s_up[mac] = 0
			s_ldown[mac] = acct ? cur_down : -1
			s_lup[mac] = acct ? cur_up : -1
		}
		seen_now[mac] = 1
		next
	}
	END {
		for (mac in s_start) {
			if (!(mac in seen_now) && now - s_seen[mac] > threshold)
				continue
			printf "%s\t%s\t%d\t%d\t%.0f\t%.0f\t%.0f\t%.0f\n", \
				mac, s_ip[mac], s_start[mac], s_seen[mac], \
				s_down[mac], s_up[mac], s_ldown[mac], s_lup[mac]
		}
	}
' > "$_TMP/clients.new"

LC_ALL=C sort -k1,1 "$_TMP/clients.new" > "$_TMP/clients.sorted"
mv "$_TMP/clients.sorted" "$SYSMON_CLIENTS_FILE.tmp" && \
	mv "$SYSMON_CLIENTS_FILE.tmp" "$SYSMON_CLIENTS_FILE"

exit 0
