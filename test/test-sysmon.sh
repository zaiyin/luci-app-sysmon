#!/bin/sh
# test-sysmon.sh — tes fungsional backend SysMon dengan /proc palsu.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIBEXEC="$ROOT/files/usr/libexec/sysmon"
TMP="$(mktemp -d /tmp/sysmon-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/proc/net" "$TMP/sys/class/net/eth0" "$TMP/sys/class/net/wwan0" "$TMP/store"
echo up > "$TMP/sys/class/net/eth0/operstate"
echo down > "$TMP/sys/class/net/wwan0/operstate"

cat > "$TMP/sysmon.config" <<'EOF'
config global 'global'
	option enabled '1'
	option refresh_interval '2'

config interfaces 'interfaces'
	list show 'eth0'
EOF

cat > "$TMP/proc/stat" <<'EOF'
cpu  1000 0 500 8000 100 0 50 0 0 0
cpu0 1000 0 500 8000 100 0 50 0 0 0
EOF
cat > "$TMP/proc/meminfo" <<'EOF'
MemTotal:        2000000 kB
MemFree:          500000 kB
MemAvailable:    1200000 kB
Buffers:          100000 kB
Cached:           400000 kB
EOF
echo "0.10 0.20 0.30 1/100 1234" > "$TMP/proc/loadavg"
echo "86400.00 80000.00" > "$TMP/proc/uptime"

write_netdev() {
	# $1=eth0_rx $2=eth0_tx $3=wwan_rx $4=wwan_tx
	cat > "$TMP/proc/net/dev" <<EOF
Inter-|   Receive                                                |  Transmit
 face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
    lo: 999999 100 0 0 0 0 0 0 999999 100 0 0 0 0 0 0
  eth0: $1 10 0 0 0 0 0 0 $2 10 0 0 0 0 0 0
 wwan0: $3 10 0 0 0 0 0 0 $4 10 0 0 0 0 0 0
EOF
}

export SYSMON_PROC_DIR="$TMP/proc"
export SYSMON_SYS_DIR="$TMP/sys"
export SYSMON_STORE_DIR="$TMP/store"
export SYSMON_CONFIG_FILE="$TMP/sysmon.config"
export SYSMON_TODAY="2026-12-11"
export SYSMON_NOW_EPOCH="$(date -d '2026-12-11 12:00:00' +%s)"
export SYSMON_SAMPLE_DELAY="0.1"
export SYSMON_SAMPLE_FILE="$TMP/client-sample.tsv"
export SYSMON_CONNTRACK="$TMP/tidak-ada-conntrack"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# 1) Run pertama: baseline saja, delta 0, lo diabaikan.
write_netdev 1000 2000 500 600
sh "$LIBEXEC/sysmon-snapshot.sh"
grep -qx "2026-12-11 eth0 0 0" "$TMP/store/usage.tsv" || fail "baseline eth0"
grep -qx "2026-12-11 wwan0 0 0" "$TMP/store/usage.tsv" || fail "baseline wwan0"
grep -q " lo " "$TMP/store/usage.tsv" && fail "lo ikut tercatat"
pass "snapshot run pertama = baseline (delta 0, lo diabaikan)"

# 2) Delta normal.
write_netdev 3000 5000 500 900
sh "$LIBEXEC/sysmon-snapshot.sh"
grep -qx "2026-12-11 eth0 2000 3000" "$TMP/store/usage.tsv" || fail "delta eth0"
grep -qx "2026-12-11 wwan0 0 300" "$TMP/store/usage.tsv" || fail "delta wwan0"
pass "snapshot delta normal"

# 3) Counter reset pada eth0 (3000->100, 5000->200): delta = counter baru.
write_netdev 100 200 700 1000
sh "$LIBEXEC/sysmon-snapshot.sh"
grep -qx "2026-12-11 eth0 2100 3200" "$TMP/store/usage.tsv" || fail "reset eth0"
grep -qx "2026-12-11 wwan0 200 400" "$TMP/store/usage.tsv" || fail "delta wwan0 pasca-reset eth0"
pass "snapshot counter reset"

# 4) Bucket lama untuk agregasi mingguan (7 hari: 5..11 Des) & bulanan.
cat >> "$TMP/store/usage.tsv" <<'EOF'
2026-12-05 eth0 1000 1000
2026-12-04 eth0 10000 10000
2026-11-30 eth0 100000 100000
EOF

# 4b) Stub client terhubung: leases + neighbor.
# - 10.0.0.119 pc-matsumoto, MAC normal, reachable (+ entri IPv6 stale
#   MAC sama harus tergabung, IPv4 yang dipakai)
# - 10.0.0.117 MAC acak 02:..., hostname '*', reachable
# - 10.0.0.130 printer, hanya di leases (lease-only)
# - 10.0.0.140 stale tanpa lease
# - INCOMPLETE / FAILED / multicast harus dilewati
cat > "$TMP/dhcp.leases" <<'EOF'
1893456000 3C:7A:9F:11:22:33 10.0.0.119 pc-matsumoto 01:3c:7a:9f:11:22:33
1893456000 02:11:22:33:44:55 10.0.0.117 * *
1893456000 00:1a:2b:3c:4d:5e 10.0.0.130 printer *
EOF
cat > "$TMP/neigh.txt" <<'EOF'
10.0.0.119 dev br-lan lladdr 3c:7a:9f:11:22:33 REACHABLE
fe80::1 dev br-lan lladdr 3c:7a:9f:11:22:33 STALE
10.0.0.117 dev br-lan lladdr 02:11:22:33:44:55 REACHABLE
10.0.0.140 dev br-lan lladdr 00:aa:bb:cc:dd:ee STALE
10.0.0.150 dev br-lan INCOMPLETE
10.0.0.151 dev br-lan lladdr 00:00:00:00:00:00 FAILED
224.0.0.1 dev br-lan lladdr 01:00:5e:00:00:01 PERMANENT
EOF
export SYSMON_LEASES="$TMP/dhcp.leases"
export SYSMON_NEIGH_FILE="$TMP/neigh.txt"

# 5) Status JSON: filter show=eth0 saja, agregasi benar, kunci lengkap.
OUT="$(sh "$LIBEXEC/sysmon-status.sh")"
echo "$OUT" | jq -e '
	.enabled == true and .refresh_interval == 2 and
	(.cpu | has("percent") and has("load1") and has("load5") and has("load15") and has("uptime")) and
	(.cpu.percent >= 0 and .cpu.percent <= 100) and
	(.memory.total_kb == 2000000 and .memory.used_kb == 800000 and
	 .memory.available_kb == 1200000 and .memory.percent == 40) and
	(.all_interfaces | index("eth0") != null and index("wwan0") != null and index("lo") == null) and
	(.interfaces | length == 1) and
	(.interfaces[0].name == "eth0" and .interfaces[0].is_up == true and
	 .interfaces[0].rx_bytes == 100 and .interfaces[0].tx_bytes == 200 and
	 .interfaces[0].usage.today_rx == 2100 and .interfaces[0].usage.today_tx == 3200 and
	 .interfaces[0].usage.week_rx == 3100 and .interfaces[0].usage.week_tx == 4200 and
	 .interfaces[0].usage.month_rx == 13100 and .interfaces[0].usage.month_tx == 14200) and
	(.usage.eth0.today_rx == 2100)
' >/dev/null || { echo "$OUT" >&2; fail "status JSON/agregasi/filter"; }
pass "status JSON + filter interface + agregasi hari/7hari/bulan"

# 5b) Client terhubung: gabungan leases+neighbor, urutan
# reachable (.117, .119) -> stale (.140) -> lease (.130).
echo "$OUT" | jq -e '
	.acct == false and
	(.clients[0].rate_down == null and .clients[0].rate_up == null and
	 .clients[0].sess_down == null and .clients[0].sess_up == null) and
	.clients_count == 4 and (.clients | length == 4) and
	(.clients[0].ip == "10.0.0.117" and .clients[0].mac == "02:11:22:33:44:55" and
	 .clients[0].mac_random == true and .clients[0].hostname == null and
	 .clients[0].dev == "br-lan" and .clients[0].state == "reachable" and
	 .clients[0].lease_expires == 1893456000) and
	(.clients[1].ip == "10.0.0.119" and .clients[1].mac == "3c:7a:9f:11:22:33" and
	 .clients[1].mac_random == false and .clients[1].hostname == "pc-matsumoto" and
	 .clients[1].state == "reachable") and
	(.clients[2].ip == "10.0.0.140" and .clients[2].hostname == null and
	 .clients[2].state == "stale" and .clients[2].lease_expires == null) and
	(.clients[3].ip == "10.0.0.130" and .clients[3].hostname == "printer" and
	 .clients[3].dev == null and .clients[3].state == "lease" and
	 .clients[3].mac_random == false)
' >/dev/null || { echo "$OUT" | jq .clients >&2; fail "clients gabungan/urutan/MAC acak"; }
pass "clients: gabungan leases+neighbor, MAC acak, lease-only, stale, INCOMPLETE dilewati"

# 5c) Fallback /proc/net/arp (neigh file tidak ada, leases tidak ada):
# entri lengkap jadi stale, incomplete (flags 0x0) dilewati.
cat > "$TMP/proc/net/arp" <<'EOF'
IP address       HW type     Flags       HW address            Mask     Device
10.0.0.160       0x1         0x2         06:aa:bb:cc:dd:01     *        br-lan
10.0.0.161       0x1         0x0         00:00:00:00:00:00     *        br-lan
EOF
OUT_ARP="$(SYSMON_LEASES="$TMP/tidak-ada.leases" \
	SYSMON_NEIGH_FILE="$TMP/tidak-ada-neigh.txt" \
	sh "$LIBEXEC/sysmon-status.sh")"
echo "$OUT_ARP" | jq -e '
	.clients_count == 1 and
	(.clients[0].ip == "10.0.0.160" and .clients[0].mac == "06:aa:bb:cc:dd:01" and
	 .clients[0].mac_random == true and .clients[0].state == "stale" and
	 .clients[0].hostname == null and .clients[0].dev == "br-lan")
' >/dev/null || { echo "$OUT_ARP" | jq .clients >&2; fail "clients fallback arp"; }
pass "clients: fallback /proc/net/arp tanpa leases"

# 6) Status terhadap /proc VM asli: JSON valid, kunci lengkap.
OUT2="$(SYSMON_PROC_DIR=/proc SYSMON_SYS_DIR=/sys SYSMON_CONFIG_FILE= \
	SYSMON_TODAY= SYSMON_NOW_EPOCH= SYSMON_LEASES= SYSMON_NEIGH_FILE= \
	sh "$LIBEXEC/sysmon-status.sh")"
echo "$OUT2" | jq -e '
	has("cpu") and has("memory") and has("interfaces") and has("usage") and
	(.acct | type == "boolean") and
	(.clients | type == "array") and (.clients_count == (.clients | length)) and
	(.clients | all(has("rate_down") and has("rate_up") and has("sess_down") and
		has("sess_up") and has("session_start") and has("last_seen"))) and
	(.cpu.percent >= 0 and .cpu.percent <= 100) and
	(.memory.total_kb > 0) and (.interfaces | length >= 1)
' >/dev/null || { echo "$OUT2" >&2; fail "status /proc asli"; }
pass "status terhadap /proc asli"

# 7) Kecepatan + pemakaian sesi per client (conntrack accounting).
# Skenario terisolasi: store/leases/neigh/conntrack/sample sendiri.
S2="$TMP/s2"
mkdir -p "$S2/store"
T0=1000000

cat > "$S2/leases" <<'EOF'
1893456000 3c:7a:9f:11:22:33 10.0.0.119 pc-matsumoto *
1893456000 02:11:22:33:44:55 10.0.0.117 * *
1893456000 00:1a:2b:3c:4d:5e 10.0.0.130 printer *
EOF
cat > "$S2/neigh" <<'EOF'
10.0.0.119 dev br-lan lladdr 3c:7a:9f:11:22:33 REACHABLE
10.0.0.117 dev br-lan lladdr 02:11:22:33:44:55 REACHABLE
fd00::5 dev br-lan lladdr 00:11:22:33:44:66 REACHABLE
EOF

# Jumlah conntrack v1: .119 down=7200 up=1800; .117 down=300 up=700;
# fd00::5 down=400 up=100; flow .200 bukan client (diabaikan).
write_ct() {
	# $1=orig bytes .119->8.8.8.8 $2=reply bytes-nya; sisanya tetap v1
	cat > "$S2/conntrack" <<EOF
ipv4     2 tcp      6 431999 ESTABLISHED src=10.0.0.119 dst=8.8.8.8 sport=1234 dport=443 packets=10 bytes=$1 src=8.8.8.8 dst=10.0.0.119 sport=443 dport=1234 packets=12 bytes=$2 [ASSURED] mark=0 use=2
ipv4     2 tcp      6 431999 ESTABLISHED src=10.0.0.119 dst=1.1.1.1 sport=1235 dport=443 packets=5 bytes=500 src=1.1.1.1 dst=10.0.0.119 sport=443 dport=1235 packets=6 bytes=1500 [ASSURED] mark=0 use=2
ipv4     2 udp      17 29 src=10.0.0.119 dst=10.0.0.117 sport=5000 dport=5001 packets=3 bytes=300 src=10.0.0.117 dst=10.0.0.119 sport=5001 dport=5000 packets=7 bytes=700 mark=0 use=2
ipv6     10 tcp      6 100 ESTABLISHED src=fd00::5 dst=2606:4700::1 sport=1234 dport=443 packets=2 bytes=100 src=2606:4700::1 dst=fd00::5 sport=443 dport=1234 packets=4 bytes=400 [ASSURED] mark=0 use=2
ipv4     2 tcp      6 100 ESTABLISHED src=10.0.0.200 dst=8.8.8.8 sport=1 dport=2 packets=9 bytes=99999 src=8.8.8.8 dst=10.0.0.200 sport=2 dport=1 packets=9 bytes=99999 mark=0 use=2
EOF
}

run_snap2() {
	SYSMON_STORE_DIR="$S2/store" SYSMON_LEASES="$S2/leases" \
	SYSMON_NEIGH_FILE="$S2/neigh" SYSMON_CONNTRACK="$S2/conntrack" \
	SYSMON_SAMPLE_FILE="$S2/sample" SYSMON_NOW_EPOCH="$1" \
	sh "$LIBEXEC/sysmon-snapshot.sh"
}
run_status2() {
	SYSMON_STORE_DIR="$S2/store" SYSMON_LEASES="$S2/leases" \
	SYSMON_NEIGH_FILE="$S2/neigh" SYSMON_CONNTRACK="$S2/conntrack" \
	SYSMON_SAMPLE_FILE="$S2/sample" SYSMON_NOW_EPOCH="$1" \
	sh "$LIBEXEC/sysmon-status.sh"
}
sess_field() { # mac kolom -> nilai dari clients.tsv
	awk -F '\t' -v mac="$1" -v col="$2" '$1 == mac { print $col }' \
		"$S2/store/clients.tsv"
}
PC=3c:7a:9f:11:22:33
HP=02:11:22:33:44:55

write_ct 1000 5000
run_snap2 $T0
[ "$(sess_field $PC 3)" = "$T0" ] || fail "sesi pc start"
[ "$(sess_field $PC 5)" = "0" ] && [ "$(sess_field $PC 6)" = "0" ] || fail "sesi pc baseline 0"
[ "$(sess_field $PC 7)" = "7200" ] && [ "$(sess_field $PC 8)" = "1800" ] || fail "baseline jumlah pc"
[ "$(sess_field $HP 7)" = "300" ] && [ "$(sess_field $HP 8)" = "700" ] || fail "baseline jumlah hp (MAC acak sesi sendiri)"
[ "$(sess_field 00:11:22:33:44:66 7)" = "400" ] || fail "baseline client IPv6"
pass "sesi client baru: baseline conntrack, total 0 (termasuk MAC acak & IPv6)"

OUT="$(run_status2 $T0)"
echo "$OUT" | jq -e '
	.acct == true and
	(.clients[] | select(.ip == "10.0.0.119") |
		.rate_down == null and .rate_up == null and
		.sess_down == 0 and .sess_up == 0 and
		.session_start == 1000000 and .last_seen == 1000000)
' >/dev/null || { echo "$OUT" | jq .clients >&2; fail "status poll pertama rate null"; }
pass "status: acct true, poll pertama rate null, sesi 0"

# Jumlah naik: .119 down +10000, up +1000 dalam 2 detik.
write_ct 2000 15000
OUT="$(run_status2 $((T0 + 2)))"
echo "$OUT" | jq -e '
	(.clients[] | select(.ip == "10.0.0.119") |
		.rate_down == 5000 and .rate_up == 500) and
	(.clients[] | select(.ip == "10.0.0.117") |
		.rate_down == 0 and .rate_up == 0)
' >/dev/null || { echo "$OUT" | jq .clients >&2; fail "rate dari cache sampel"; }
pass "rate real-time per client dari cache sampel (arah down/up benar)"

run_snap2 $((T0 + 60))
[ "$(sess_field $PC 5)" = "10000" ] && [ "$(sess_field $PC 6)" = "1000" ] || fail "akumulasi sesi pc"
[ "$(sess_field $HP 5)" = "0" ] || fail "sesi hp tetap 0"
OUT="$(run_status2 $((T0 + 60)))"
echo "$OUT" | jq -e '
	(.clients[] | select(.ip == "10.0.0.119") |
		.sess_down == 10000 and .sess_up == 1000 and
		.session_start == 1000000 and .last_seen == 1000060 and
		.rate_down == 0) and
	(.clients[] | select(.ip == "10.0.0.130") | .sess_down == 0)
' >/dev/null || { echo "$OUT" | jq .clients >&2; fail "sesi di status JSON"; }
pass "pemakaian sesi terakumulasi di snapshot, tampil di status"

# Jumlah turun (flow kedaluwarsa): rate 0, sesi tidak menggelembung.
cat > "$S2/conntrack" <<'EOF'
ipv4     2 tcp      6 100 ESTABLISHED src=10.0.0.119 dst=8.8.8.8 sport=1234 dport=443 packets=2 bytes=100 src=8.8.8.8 dst=10.0.0.119 sport=443 dport=1234 packets=2 bytes=200 [ASSURED] mark=0 use=2
ipv6     10 tcp      6 100 ESTABLISHED src=fd00::5 dst=2606:4700::1 sport=1234 dport=443 packets=2 bytes=100 src=2606:4700::1 dst=fd00::5 sport=443 dport=1234 packets=4 bytes=400 [ASSURED] mark=0 use=2
EOF
OUT="$(run_status2 $((T0 + 62)))"
echo "$OUT" | jq -e '
	(.clients[] | select(.ip == "10.0.0.119") |
		.rate_down == 0 and .rate_up == 0)
' >/dev/null || { echo "$OUT" | jq .clients >&2; fail "rate saat jumlah turun"; }
run_snap2 $((T0 + 120))
[ "$(sess_field $PC 5)" = "10000" ] && [ "$(sess_field $PC 6)" = "1000" ] || fail "sesi menggelembung saat flow kedaluwarsa"
[ "$(sess_field $PC 7)" = "200" ] || fail "baseline ulang setelah turun"
# Tumbuh lagi dari baseline baru: down 200->1200, up 100->600.
cat > "$S2/conntrack" <<'EOF'
ipv4     2 tcp      6 100 ESTABLISHED src=10.0.0.119 dst=8.8.8.8 sport=1234 dport=443 packets=9 bytes=600 src=8.8.8.8 dst=10.0.0.119 sport=443 dport=1234 packets=9 bytes=1200 [ASSURED] mark=0 use=2
EOF
run_snap2 $((T0 + 180))
[ "$(sess_field $PC 5)" = "11000" ] && [ "$(sess_field $PC 6)" = "1500" ] || fail "akumulasi setelah baseline ulang"
pass "jumlah conntrack turun: rate 0, sesi tidak menggelembung, baseline ulang"

# Sesi berakhir: .117 hilang >10 menit -> state dibuang; muncul lagi
# dengan MAC berputar -> sesi baru.
grep -v '10.0.0.117' "$S2/leases" > "$S2/leases.tmp" && mv "$S2/leases.tmp" "$S2/leases"
grep -v '10.0.0.117' "$S2/neigh" > "$S2/neigh.tmp" && mv "$S2/neigh.tmp" "$S2/neigh"
run_snap2 $((T0 + 480))
[ -n "$(sess_field $HP 3)" ] || fail "sesi hp dibuang terlalu cepat"
run_snap2 $((T0 + 781))
[ -z "$(sess_field $HP 3)" ] || fail "sesi hp tidak berakhir setelah >10 menit"
echo "1893456000 06:11:22:33:44:55 10.0.0.117 * *" >> "$S2/leases"
echo "10.0.0.117 dev br-lan lladdr 06:11:22:33:44:55 REACHABLE" >> "$S2/neigh"
run_snap2 $((T0 + 840))
[ "$(sess_field 06:11:22:33:44:55 3)" = "$((T0 + 840))" ] || fail "sesi baru MAC berputar"
[ "$(sess_field 06:11:22:33:44:55 5)" = "0" ] || fail "sesi baru total 0"
pass "sesi berakhir setelah >10 menit tidak terlihat; MAC berputar = sesi baru"

# acct mati: status null, snapshot sentinel -1, menyala lagi = baseline.
sed 's/ bytes=[0-9]*//g' "$S2/conntrack" > "$S2/conntrack.tmp" && mv "$S2/conntrack.tmp" "$S2/conntrack"
OUT="$(run_status2 $((T0 + 900)))"
echo "$OUT" | jq -e '
	.acct == false and
	(.clients[] | select(.ip == "10.0.0.119") |
		.rate_down == null and .sess_down == null and .sess_up == null and
		.session_start == 1000000)
' >/dev/null || { echo "$OUT" | jq .clients >&2; fail "acct mati status"; }
run_snap2 $((T0 + 900))
[ "$(sess_field $PC 7)" = "-1" ] || fail "sentinel acct mati"
cat > "$S2/conntrack" <<'EOF'
ipv4     2 tcp      6 100 ESTABLISHED src=10.0.0.119 dst=8.8.8.8 sport=1234 dport=443 packets=9 bytes=888888 src=8.8.8.8 dst=10.0.0.119 sport=443 dport=1234 packets=9 bytes=999999 [ASSURED] mark=0 use=2
EOF
run_snap2 $((T0 + 960))
[ "$(sess_field $PC 5)" = "11000" ] || fail "delta raksasa setelah acct menyala lagi"
sed -i 's/bytes=999999/bytes=1000999/' "$S2/conntrack"
run_snap2 $((T0 + 1020))
[ "$(sess_field $PC 5)" = "12000" ] || fail "akumulasi normal setelah baseline acct"
pass "acct mati: null di status, sentinel di snapshot, menyala lagi baseline saja"

echo "SEMUA TES LULUS"
