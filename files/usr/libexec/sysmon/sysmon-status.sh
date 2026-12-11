#!/bin/sh
# sysmon-status.sh — status real-time + pemakaian data, output JSON.
# Dipanggil LuCI lewat rpcd (fs.exec). Dua sampel /proc berjarak
# SYSMON_SAMPLE_DELAY detik (default 0.2) untuk %CPU dan rate interface.

_DIR="$(dirname "$0")"
. "$_DIR/sysmon-lib.sh"

_DELAY="${SYSMON_SAMPLE_DELAY:-0.2}"
_TMP="$(mktemp -d /tmp/sysmon-status.XXXXXX)" || exit 1
trap 'rm -rf "$_TMP"' EXIT INT TERM

ENABLED=0; sysmon_enabled && ENABLED=1
REFRESH="$(sysmon_config_get global refresh_interval 2)"
case "$REFRESH" in ''|*[!0-9]*) REFRESH=2 ;; esac
[ "$REFRESH" -lt 1 ] && REFRESH=1
[ "$REFRESH" -gt 60 ] && REFRESH=60
SHOW_LIST="$(sysmon_config_get interfaces show '')"
TODAY="$(sysmon_today)"
MONTH="$(printf '%s' "$TODAY" | cut -c1-7)"
NOW_EPOCH="$(sysmon_now_epoch)"

# Daftar tanggal 7 hari terakhir (termasuk hari ini) untuk kolom mingguan.
WEEK_DATES=""
_i=0
while [ "$_i" -lt 7 ]; do
	_d="$(date -d "@$((NOW_EPOCH - _i * 86400))" +%F 2>/dev/null)"
	[ -n "$_d" ] && WEEK_DATES="$WEEK_DATES $_d"
	_i=$((_i + 1))
done
[ -n "$WEEK_DATES" ] || WEEK_DATES=" $TODAY"

cpu_sample() {
	awk '$1 == "cpu" {
		total = 0
		for (i = 2; i <= NF; i++) total += $i
		idle = $5 + $6
		printf "%.0f %.0f\n", total, idle
		exit
	}' "$SYSMON_PROC_DIR/stat" 2>/dev/null
}
uptime_now() {
	awk '{ print $1; exit }' "$SYSMON_PROC_DIR/uptime" 2>/dev/null
}

set -- $(cpu_sample); CPU_TOTAL1="${1:-0}"; CPU_IDLE1="${2:-0}"
UP1="$(uptime_now)"; UP1="${UP1:-0}"
sysmon_read_netdev > "$_TMP/net1.txt"

sleep "$_DELAY" 2>/dev/null || sleep 1

set -- $(cpu_sample); CPU_TOTAL2="${1:-0}"; CPU_IDLE2="${2:-0}"
UP2="$(uptime_now)"; UP2="${UP2:-0}"
sysmon_read_netdev > "$_TMP/net2.txt"

ELAPSED="$(awk -v a="$UP1" -v b="$UP2" -v d="$_DELAY" \
	'BEGIN { e = b - a; if (e <= 0) e = d; if (e <= 0) e = 1; printf "%.3f", e }')"
CPU_PERCENT="$(awk -v t1="$CPU_TOTAL1" -v t2="$CPU_TOTAL2" \
	-v i1="$CPU_IDLE1" -v i2="$CPU_IDLE2" 'BEGIN {
		dt = t2 - t1; di = i2 - i1
		if (dt <= 0) { print 0; exit }
		p = 100 * (1 - di / dt)
		if (p < 0) p = 0; if (p > 100) p = 100
		printf "%.1f", p
	}')"

set -- $(cat "$SYSMON_PROC_DIR/loadavg" 2>/dev/null)
LOAD1="${1:-0}"; LOAD5="${2:-0}"; LOAD15="${3:-0}"
UPTIME_SEC="$(awk -v u="$UP2" 'BEGIN { printf "%d", u }')"

# Memori (kB): used = total - available (fallback total-free-buffers-cached).
set -- $(awk '
	/^MemTotal:/     { total = $2 }
	/^MemFree:/      { free = $2 }
	/^MemAvailable:/ { avail = $2 }
	/^Buffers:/      { buffers = $2 }
	/^Cached:/       { cached = $2 }
	END {
		if (avail == "") avail = free + buffers + cached
		used = total - avail
		if (used < 0) used = 0
		pct = (total > 0) ? 100 * used / total : 0
		printf "%d %d %d %d %.1f", total, used, free, avail, pct
	}' "$SYSMON_PROC_DIR/meminfo" 2>/dev/null)
MEM_TOTAL="${1:-0}"; MEM_USED="${2:-0}"; MEM_FREE="${3:-0}"
MEM_AVAIL="${4:-0}"; MEM_PERCENT="${5:-0}"

# Agregasi pemakaian dari usage.tsv:
# iface today_rx today_tx week_rx week_tx month_rx month_tx
if [ -f "$SYSMON_USAGE_FILE" ]; then
	awk -v today="$TODAY" -v month="$MONTH" -v week="$WEEK_DATES" '
		BEGIN { n = split(week, w, " "); for (i = 1; i <= n; i++) inweek[w[i]] = 1 }
		NF >= 4 {
			iface = $2; ifaces[iface] = 1
			if ($1 == today) { trx[iface] += $3; ttx[iface] += $4 }
			if ($1 in inweek) { wrx[iface] += $3; wtx[iface] += $4 }
			if (substr($1, 1, 7) == month) { mrx[iface] += $3; mtx[iface] += $4 }
		}
		END {
			for (i in ifaces)
				printf "%s %.0f %.0f %.0f %.0f %.0f %.0f\n", i, \
					trx[i], ttx[i], wrx[i], wtx[i], mrx[i], mtx[i]
		}
	' "$SYSMON_USAGE_FILE" > "$_TMP/usage-agg.txt"
else
	: > "$_TMP/usage-agg.txt"
fi

# Status up per interface.
: > "$_TMP/up.txt"
while read -r _iface _rx _tx; do
	[ "$_iface" = "lo" ] && continue
	printf '%s %s\n' "$_iface" "$(sysmon_is_up "$_iface")" >> "$_TMP/up.txt"
done < "$_TMP/net2.txt"

# Gabungkan sampel + usage -> TSV per interface yang ditampilkan.
{
	echo "__NET1__"; cat "$_TMP/net1.txt"
	echo "__NET2__"; cat "$_TMP/net2.txt"
	echo "__UP__";   cat "$_TMP/up.txt"
	echo "__USE__";  cat "$_TMP/usage-agg.txt"
} | awk -v show="$SHOW_LIST" -v elapsed="$ELAPSED" '
	BEGIN {
		nshow = split(show, s, " ")
		for (i = 1; i <= nshow; i++) if (s[i] != "") want[s[i]] = 1
	}
	$0 == "__NET1__" { state = 1; next }
	$0 == "__NET2__" { state = 2; next }
	$0 == "__UP__"   { state = 3; next }
	$0 == "__USE__"  { state = 4; next }
	state == 1 && NF >= 3 { rx1[$1] = $2; tx1[$1] = $3; next }
	state == 2 && NF >= 3 { order[++count] = $1; rx2[$1] = $2; tx2[$1] = $3; next }
	state == 3 && NF >= 2 { up[$1] = $2; next }
	state == 4 && NF >= 7 {
		trx[$1] = $2; ttx[$1] = $3; wrx[$1] = $4
		wtx[$1] = $5; mrx[$1] = $6; mtx[$1] = $7
		next
	}
	END {
		for (k = 1; k <= count; k++) {
			iface = order[k]
			if (iface == "lo") continue
			if (nshow > 0 && !(iface in want)) continue
			drx = (iface in rx1) ? ((rx2[iface] >= rx1[iface]) ? rx2[iface] - rx1[iface] : rx2[iface]) : 0
			dtx = (iface in tx1) ? ((tx2[iface] >= tx1[iface]) ? tx2[iface] - tx1[iface] : tx2[iface]) : 0
			printf "%s %.0f %.0f %.0f %.0f %d %.0f %.0f %.0f %.0f %.0f %.0f\n", \
				iface, rx2[iface], tx2[iface], drx / elapsed, dtx / elapsed, \
				((iface in up) ? up[iface] : 1), \
				trx[iface], ttx[iface], wrx[iface], wtx[iface], mrx[iface], mtx[iface]
		}
	}
' > "$_TMP/ifaces.tsv"

ALL_IFACES_JSON="$(awk '$1 != "lo" { print $1 }' "$_TMP/net2.txt" | jq -R -s 'split("\n") | map(select(length > 0))')"
IFACES_JSON="$(jq -R -s '
	split("\n") | map(select(length > 0) | split(" ") | {
		name: .[0],
		rx_bytes: (.[1] | tonumber),
		tx_bytes: (.[2] | tonumber),
		rx_rate: (.[3] | tonumber),
		tx_rate: (.[4] | tonumber),
		is_up: (.[5] == "1"),
		usage: {
			today_rx: (.[6] | tonumber), today_tx: (.[7] | tonumber),
			week_rx: (.[8] | tonumber),  week_tx: (.[9] | tonumber),
			month_rx: (.[10] | tonumber), month_tx: (.[11] | tonumber)
		}
	})' "$_TMP/ifaces.tsv")"

# Client terhubung: DHCP leases + neighbor table (lihat sysmon-lib.sh),
# ditambah kecepatan real-time + pemakaian sesi dari conntrack accounting.
# Rate dihitung dari cache sampel sebelumnya (/tmp) supaya poll 2 detik
# tidak perlu dua kali parse conntrack: rate = delta jumlah byte per IP
# dibagi selang waktu antar-poll. Jumlah turun (flow kedaluwarsa) ->
# delta 0. Cache basi (>60 dtk, mis. halaman baru dibuka lagi) atau poll
# pertama -> rate null (baseline saja). Rate dibatasi 1,25 GB/dtk
# (10 Gbps) supaya lonjakan semu tidak tampil absurd.
# Sesi (sess_*, session_start, last_seen) dari clients.tsv yang dirawat
# sysmon-snapshot.sh tiap menit. acct mati -> rate & sess null.
sysmon_clients_tsv > "$_TMP/clients.tsv"
CLIENT_IPS="$(cut -f1 "$_TMP/clients.tsv" | tr '\n' ' ')"
sysmon_conntrack_sums "$CLIENT_IPS" > "$_TMP/sums.tsv"
ACCT="$(awk -F '\t' '$1 == "acct" { print $2; exit }' "$_TMP/sums.tsv")"
[ "$ACCT" = "1" ] || ACCT=0

# Salin sampel lama dulu, baru timpa cache dengan sampel sekarang.
: > "$_TMP/prev-sample.txt"
[ -r "$SYSMON_SAMPLE_FILE" ] && cp "$SYSMON_SAMPLE_FILE" "$_TMP/prev-sample.txt"
if [ "$ACCT" = "1" ]; then
	# Tulis cache sampel baru (atomik) untuk poll berikutnya.
	{
		printf '%s\n' "$NOW_EPOCH"
		awk -F '\t' '$1 != "acct" { printf "%s %.0f %.0f\n", $1, $2, $3 }' \
			"$_TMP/sums.tsv"
	} > "$SYSMON_SAMPLE_FILE.tmp.$$" 2>/dev/null && \
		mv "$SYSMON_SAMPLE_FILE.tmp.$$" "$SYSMON_SAMPLE_FILE" 2>/dev/null
else
	# acct mati: buang cache supaya saat menyala lagi mulai dari baseline.
	rm -f "$SYSMON_SAMPLE_FILE" 2>/dev/null
	: > "$_TMP/prev-sample.txt"
fi
CLIENTS_JSON="$( {
	echo "__CLIENTS__"; cat "$_TMP/clients.tsv"
	echo "__SUMS__";    cat "$_TMP/sums.tsv"
	echo "__PREV__";    cat "$_TMP/prev-sample.txt" 2>/dev/null
	echo "__SESS__";    cat "$SYSMON_CLIENTS_FILE" 2>/dev/null
} | awk -v now="$NOW_EPOCH" -v acct="$ACCT" '
	BEGIN { FS = "\t"; prev_epoch = 0 }
	$0 == "__CLIENTS__" { state = 1; next }
	$0 == "__SUMS__"    { state = 2; next }
	$0 == "__PREV__"    { state = 3; next }
	$0 == "__SESS__"    { state = 4; next }
	state == 1 && NF >= 7 {
		order[++count] = $0
		ip_of[count] = $1; mac_of[count] = $2
		next
	}
	state == 2 && $1 != "acct" && NF >= 3 {
		sum_down[$1] = $2; sum_up[$1] = $3; next
	}
	state == 3 {
		# Format cache: baris 1 epoch, lalu "ip down up" (spasi).
		if (prev_epoch == 0 && NF == 1) { prev_epoch = $1; next }
		split($0, p, " ")
		if (p[1] != "") { prev_down[p[1]] = p[2]; prev_up[p[1]] = p[3] }
		next
	}
	state == 4 && NF >= 8 {
		sess_start[$1] = $3; sess_seen[$1] = $4
		sess_down[$1] = $5; sess_up[$1] = $6
		next
	}
	END {
		elapsed = now - prev_epoch
		rate_ok = (acct && prev_epoch > 0 && elapsed > 0 && elapsed <= 60)
		for (k = 1; k <= count; k++) {
			ip = ip_of[k]; mac = mac_of[k]
			rate_down = ""; rate_up = ""
			if (rate_ok && (ip in prev_down)) {
				dd = sum_down[ip] - prev_down[ip]
				du = sum_up[ip] - prev_up[ip]
				if (dd < 0) dd = 0
				if (du < 0) du = 0
				rate_down = dd / elapsed
				rate_up = du / elapsed
				if (rate_down > 1250000000) rate_down = 1250000000
				if (rate_up > 1250000000) rate_up = 1250000000
				rate_down = sprintf("%.0f", rate_down)
				rate_up = sprintf("%.0f", rate_up)
			}
			sd = ""; su = ""; ss = ""; sl = ""
			if (mac in sess_start) {
				ss = sess_start[mac]; sl = sess_seen[mac]
				if (acct) { sd = sess_down[mac]; su = sess_up[mac] }
			}
			printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", order[k], \
				rate_down, rate_up, sd, su, ss, sl
		}
	}
' | jq -R -s '
	split("\n") | map(select(length > 0) | split("\t") | {
		ip: .[0],
		mac: .[1],
		hostname: (if .[2] == "" then null else .[2] end),
		dev: (if .[3] == "" then null else .[3] end),
		state: .[4],
		mac_random: (.[5] == "1"),
		lease_expires: (if .[6] == "" or .[6] == null then null else (.[6] | tonumber) end),
		rate_down: (if .[7] == "" or .[7] == null then null else (.[7] | tonumber) end),
		rate_up: (if .[8] == "" or .[8] == null then null else (.[8] | tonumber) end),
		sess_down: (if .[9] == "" or .[9] == null then null else (.[9] | tonumber) end),
		sess_up: (if .[10] == "" or .[10] == null then null else (.[10] | tonumber) end),
		session_start: (if .[11] == "" or .[11] == null then null else (.[11] | tonumber) end),
		last_seen: (if .[12] == "" or .[12] == null then null else (.[12] | tonumber) end)
	})')"
[ -n "$CLIENTS_JSON" ] || CLIENTS_JSON='[]'

jq -n \
	--argjson enabled "$ENABLED" \
	--argjson refresh_interval "$REFRESH" \
	--argjson timestamp "$NOW_EPOCH" \
	--argjson cpu_percent "$CPU_PERCENT" \
	--argjson load1 "$LOAD1" --argjson load5 "$LOAD5" --argjson load15 "$LOAD15" \
	--argjson uptime "$UPTIME_SEC" \
	--argjson mem_total "$MEM_TOTAL" --argjson mem_used "$MEM_USED" \
	--argjson mem_free "$MEM_FREE" --argjson mem_avail "$MEM_AVAIL" \
	--argjson mem_percent "$MEM_PERCENT" \
	--argjson interfaces "$IFACES_JSON" \
	--argjson all_interfaces "$ALL_IFACES_JSON" \
	--argjson clients "$CLIENTS_JSON" \
	--argjson acct "$ACCT" \
	'{
		enabled: ($enabled == 1),
		acct: ($acct == 1),
		refresh_interval: $refresh_interval,
		timestamp: $timestamp,
		cpu: {
			percent: $cpu_percent,
			load1: $load1, load5: $load5, load15: $load15,
			uptime: $uptime
		},
		memory: {
			total_kb: $mem_total, used_kb: $mem_used,
			free_kb: $mem_free, available_kb: $mem_avail,
			percent: $mem_percent
		},
		interfaces: $interfaces,
		all_interfaces: $all_interfaces,
		clients: $clients,
		clients_count: ($clients | length),
		usage: ($interfaces | map({(.name): .usage}) | add // {})
	}'
