# sysmon-lib.sh — helper bersama sysmon-status.sh & sysmon-snapshot.sh
# Tanpa netdata/vnstat: hanya /proc, awk, jq, uci.
# Variabel lingkungan (untuk tes di VM; di router biarkan kosong):
#   SYSMON_PROC_DIR    (default /proc)
#   SYSMON_SYS_DIR     (default /sys)
#   SYSMON_STORE_DIR   (default /etc/sysmon)
#   SYSMON_CONFIG_FILE (file UCI untuk tes; kosong = pakai perintah uci)
#   SYSMON_TODAY       (YYYY-MM-DD, untuk tes)
#   SYSMON_NOW_EPOCH   (epoch detik, untuk tes)
#   SYSMON_LEASES      (default /tmp/dhcp.leases)
#   SYSMON_NEIGH_FILE  (file berisi output "ip neigh show", untuk tes;
#                       kosong = jalankan ip neigh, fallback /proc/net/arp)
#   SYSMON_OWN_IPS     (daftar IP router dipisah spasi, untuk tes)
#   SYSMON_CONNTRACK   (default $SYSMON_PROC_DIR/net/nf_conntrack)
#   SYSMON_SAMPLE_FILE (cache sampel rate client,
#                       default /tmp/sysmon-client-sample.tsv)

SYSMON_PROC_DIR="${SYSMON_PROC_DIR:-/proc}"
SYSMON_SYS_DIR="${SYSMON_SYS_DIR:-/sys}"
SYSMON_STORE_DIR="${SYSMON_STORE_DIR:-/etc/sysmon}"
SYSMON_USAGE_FILE="$SYSMON_STORE_DIR/usage.tsv"
SYSMON_LAST_FILE="$SYSMON_STORE_DIR/last.tsv"
SYSMON_CLIENTS_FILE="$SYSMON_STORE_DIR/clients.tsv"
SYSMON_SAMPLE_FILE="${SYSMON_SAMPLE_FILE:-/tmp/sysmon-client-sample.tsv}"

# sysmon_config_get <section> <option> <default>
# Untuk list option (mis. interfaces.show) hasilnya dipisah spasi.
sysmon_config_get() {
	local _sec="$1" _opt="$2" _def="$3" _val=""
	if [ -n "$SYSMON_CONFIG_FILE" ] && [ -f "$SYSMON_CONFIG_FILE" ]; then
		_val="$(awk -v sec="$_sec" -v opt="$_opt" '
			$1 == "config" {
				cur = $3; gsub(/['\''"]/, "", cur); next
			}
			cur == sec && ($1 == "option" || $1 == "list") && $2 == opt {
				v = $3; gsub(/['\''"]/, "", v)
				out = out (out == "" ? "" : " ") v
			}
			END { print out }
		' "$SYSMON_CONFIG_FILE")"
	elif command -v uci >/dev/null 2>&1; then
		_val="$(uci -q get "sysmon.$_sec.$_opt" 2>/dev/null)"
	fi
	if [ -n "$_val" ]; then
		printf '%s\n' "$_val"
	else
		printf '%s\n' "$_def"
	fi
}

sysmon_enabled() {
	[ "$(sysmon_config_get global enabled 1)" = "1" ]
}

sysmon_today() {
	if [ -n "$SYSMON_TODAY" ]; then
		printf '%s\n' "$SYSMON_TODAY"
	else
		date +%F
	fi
}

sysmon_now_epoch() {
	if [ -n "$SYSMON_NOW_EPOCH" ]; then
		printf '%s\n' "$SYSMON_NOW_EPOCH"
	else
		date +%s
	fi
}

# sysmon_read_netdev [file] -> "iface rx_bytes tx_bytes" per baris (termasuk lo)
sysmon_read_netdev() {
	local _f="${1:-$SYSMON_PROC_DIR/net/dev}"
	[ -r "$_f" ] || return 0
	awk '
		NR <= 2 { next }
		{
			name = $1; sub(/:$/, "", name)
			if (name == "") next
			printf "%s %.0f %.0f\n", name, $2, $10
		}
	' "$_f"
}

# sysmon_is_up <iface> -> 1 bila up/unknown, 0 bila down
sysmon_is_up() {
	local _f="$SYSMON_SYS_DIR/class/net/$1/operstate" _st=""
	if [ -r "$_f" ]; then
		_st="$(cat "$_f" 2>/dev/null)"
		case "$_st" in
			up|unknown|"") echo 1 ;;
			*) echo 0 ;;
		esac
	else
		echo 1
	fi
}

# --- Client terhubung -------------------------------------------------------
# Gabungan DHCP leases + tabel neighbor (ip neigh / /proc/net/arp),
# digabung per MAC (fallback per IP untuk hostname/lease).
# MAC acak (private/random MAC) dikenali dari bit locally-administered:
# digit hex kedua oktet pertama termasuk {2,6,a,e}.

# sysmon_parse_neigh: stdin output "ip neigh show" ->
# "ip<TAB>mac<TAB>dev<TAB>reachable|stale" per baris.
sysmon_parse_neigh() {
	awk '{
		ip = $1; dev = ""; mac = ""; state = $NF
		for (i = 2; i < NF; i++) {
			if ($i == "dev") dev = $(i + 1)
			else if ($i == "lladdr") mac = tolower($(i + 1))
		}
		if (mac == "" || mac == "00:00:00:00:00:00") next
		if (state == "FAILED" || state == "INCOMPLETE") next
		st = (state == "REACHABLE" || state == "PERMANENT") ? "reachable" : "stale"
		printf "%s\t%s\t%s\t%s\n", ip, mac, dev, st
	}'
}

# sysmon_parse_arp: stdin /proc/net/arp -> format sama (state selalu stale,
# file ARP tidak punya state; entri incomplete flags 0x0 dilewati).
sysmon_parse_arp() {
	awk 'NR > 1 {
		mac = tolower($4)
		if (mac == "" || mac == "00:00:00:00:00:00") next
		if ($3 == "0x0") next
		printf "%s\t%s\t%s\tstale\n", $1, mac, $6
	}'
}

# sysmon_clients_tsv ->
# "ip<TAB>mac<TAB>hostname<TAB>dev<TAB>state<TAB>mac_random(0/1)<TAB>lease_expires"
# terurut: reachable, stale, lease; dalam grup per IP numerik naik.
sysmon_clients_tsv() {
	local _leases="${SYSMON_LEASES:-/tmp/dhcp.leases}"
	local _tmp _neigh_src="live"
	_tmp="$(mktemp -d /tmp/sysmon-clients.XXXXXX)" || return 0

	# Sumber neighbor: file tes > ip neigh > /proc/net/arp.
	if [ -n "$SYSMON_NEIGH_FILE" ] && [ -r "$SYSMON_NEIGH_FILE" ]; then
		sysmon_parse_neigh < "$SYSMON_NEIGH_FILE" > "$_tmp/neigh.tsv"
		_neigh_src="file"
	elif [ -z "$SYSMON_NEIGH_FILE" ] && command -v ip >/dev/null 2>&1; then
		ip neigh show 2>/dev/null | sysmon_parse_neigh > "$_tmp/neigh.tsv"
	else
		if [ -r "$SYSMON_PROC_DIR/net/arp" ]; then
			sysmon_parse_arp < "$SYSMON_PROC_DIR/net/arp" > "$_tmp/neigh.tsv"
		else
			: > "$_tmp/neigh.tsv"
		fi
		_neigh_src="arp"
	fi

	# IP router sendiri (dilewati): override tes, atau ip addr saat live.
	: > "$_tmp/own.txt"
	if [ -n "$SYSMON_OWN_IPS" ]; then
		printf '%s\n' $SYSMON_OWN_IPS > "$_tmp/own.txt"
	elif [ "$_neigh_src" = "live" ] && command -v ip >/dev/null 2>&1; then
		ip -o addr show 2>/dev/null | awk '{
			for (i = 1; i <= NF; i++)
				if ($i == "inet" || $i == "inet6") {
					a = $(i + 1); sub(/\/.*/, "", a); print a
				}
		}' > "$_tmp/own.txt"
	fi

	[ -r "$_leases" ] || _leases=/dev/null
	{
		echo "__OWN__";   cat "$_tmp/own.txt"
		echo "__LEASE__"; cat "$_leases"
		echo "__NEIGH__"; cat "$_tmp/neigh.tsv"
	} | awk '
		function bad_ip(ip,   o) {
			if (ip == "" || ip == "0.0.0.0" || ip == "255.255.255.255") return 1
			if (ip in own) return 1
			if (index(ip, ":") > 0)
				return (substr(tolower(ip), 1, 2) == "ff") ? 1 : 0
			split(ip, o, ".")
			if (o[1] >= 224 && o[1] <= 239) return 1
			return 0
		}
		function ip_key(ip,   o) {
			if (index(ip, ":") > 0) return "z" ip
			split(ip, o, ".")
			return sprintf("%03d%03d%03d%03d", o[1], o[2], o[3], o[4])
		}
		function is_random(mac) {
			return (index("26ae", substr(mac, 2, 1)) > 0) ? 1 : 0
		}
		$0 == "__OWN__"   { state = 1; next }
		$0 == "__LEASE__" { state = 2; next }
		$0 == "__NEIGH__" { state = 3; next }
		state == 1 && NF >= 1 { own[$1] = 1; next }
		state == 2 && NF >= 3 {
			# <expiry> <mac> <ip> <hostname> <clientid>
			mac = tolower($2); ip = $3
			if (mac !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/) next
			if (bad_ip(ip)) next
			lexp = ($1 ~ /^[0-9]+$/) ? $1 : ""
			host = ($4 == "*" || $4 == "") ? "" : $4
			if (!(mac in l_ip) || lexp + 0 >= l_exp[mac] + 0) {
				l_ip[mac] = ip; l_host[mac] = host; l_exp[mac] = lexp
			}
			lease_by_ip[ip] = mac
			next
		}
		state == 3 && NF >= 4 {
			ip = $1; mac = $2; dev = $3; st = $4
			if (mac !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/) next
			if (bad_ip(ip)) next
			# Per MAC simpan entri terbaik: reachable > stale, IPv4 > IPv6.
			score = ((st == "reachable") ? 2 : 0) + ((index(ip, ":") > 0) ? 0 : 1)
			if (!(mac in n_ip) || score > n_score[mac]) {
				n_ip[mac] = ip; n_dev[mac] = dev
				n_state[mac] = st; n_score[mac] = score
			}
			next
		}
		END {
			for (mac in n_ip) {
				host = ""; lexp = ""
				if (mac in l_ip) {
					host = l_host[mac]; lexp = l_exp[mac]
					consumed[mac] = 1
				} else if ((n_ip[mac] in lease_by_ip) && \
				           !(lease_by_ip[n_ip[mac]] in n_ip)) {
					# Fallback per IP: MAC berputar, IP sama.
					lm = lease_by_ip[n_ip[mac]]
					host = l_host[lm]; lexp = l_exp[lm]
					consumed[lm] = 1
				}
				grp = (n_state[mac] == "reachable") ? 0 : 1
				printf "%d\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%s\n", \
					grp, ip_key(n_ip[mac]), n_ip[mac], mac, host, \
					n_dev[mac], n_state[mac], is_random(mac), lexp
			}
			for (mac in l_ip) {
				if ((mac in n_ip) || (mac in consumed)) continue
				printf "%d\t%s\t%s\t%s\t%s\t%s\tlease\t%d\t%s\n", \
					2, ip_key(l_ip[mac]), l_ip[mac], mac, l_host[mac], \
					"", is_random(mac), l_exp[mac]
			}
		}
	' | sort -t "$(printf '\t')" -k1,1n -k2,2 | cut -f3-
	rm -rf "$_tmp"
}

# --- Trafik per client (conntrack accounting) -------------------------------
# Wi-Fi di topologi user adalah AP terpisah, jadi client terlihat sebagai
# IP LAN kabel di router ini: trafik per client dihitung per IP dari
# /proc/net/nf_conntrack (butuh net.netfilter.nf_conntrack_acct=1 supaya
# field bytes= ada; init script menyalakannya).
#
# Arah: orig src=client -> upload client; reply dst=client -> download
# client. Flow LAN-ke-LAN ikut terhitung dua arah dengan benar
# (orig dst=client = download, reply src=client = upload).
# IPv4 dan IPv6 sama-sama diparse (format barisnya sama).
#
# PENTING soal delta: jumlah byte per IP dari conntrack TURUN terus saat
# flow kedaluwarsa/ditutup — beda dengan counter interface yang turun
# hanya saat reset. Jadi delta saat jumlah turun = 0 lalu baseline
# diulang; delta = jumlah sekarang akan menggelembungkan sesi client
# idle (flow lama kedaluwarsa bertahap, tiap penurunan menambah lagi).

# sysmon_conntrack_sums "ip1 ip2 ..." ->
#   baris 1: "acct<TAB>1|0"
#   lalu per IP yang diminta: "ip<TAB>down_bytes<TAB>up_bytes"
# acct: dari sysctl nf_conntrack_acct bila terbaca; bila tidak, dari ada
# tidaknya field bytes= di file conntrack.
sysmon_conntrack_sums() {
	local _ct="${SYSMON_CONNTRACK:-$SYSMON_PROC_DIR/net/nf_conntrack}"
	local _sysctl="$SYSMON_PROC_DIR/sys/net/netfilter/nf_conntrack_acct"
	local _acct=""
	if [ -r "$_sysctl" ]; then
		_acct="$(cat "$_sysctl" 2>/dev/null)"
		case "$_acct" in 0|1) ;; *) _acct="" ;; esac
	fi
	[ -r "$_ct" ] || _ct=/dev/null
	awk -v ips="$1" -v acct="$_acct" '
		BEGIN {
			n = split(ips, a, " ")
			for (i = 1; i <= n; i++)
				if (a[i] != "") { want[a[i]] = 1; order[++cnt] = a[i] }
			saw_bytes = 0
		}
		{
			nsrc = 0; ndst = 0; nbytes = 0
			for (i = 1; i <= NF; i++) {
				if (substr($i, 1, 4) == "src=")
					src[++nsrc] = substr($i, 5)
				else if (substr($i, 1, 4) == "dst=")
					dst[++ndst] = substr($i, 5)
				else if (substr($i, 1, 6) == "bytes=") {
					byt[++nbytes] = substr($i, 7) + 0
					saw_bytes = 1
				}
			}
			if (nsrc < 1 || ndst < 1) next
			# orig = trio pertama, reply = trio kedua.
			if (nbytes >= 1) {
				if (src[1] in want) up[src[1]] += byt[1]
				if (dst[1] in want) down[dst[1]] += byt[1]
			}
			if (nsrc >= 2 && ndst >= 2 && nbytes >= 2) {
				if (dst[2] in want) down[dst[2]] += byt[2]
				if (src[2] in want) up[src[2]] += byt[2]
			}
		}
		END {
			if (acct == "") acct = saw_bytes ? 1 : 0
			printf "acct\t%d\n", acct
			for (k = 1; k <= cnt; k++)
				printf "%s\t%.0f\t%.0f\n", order[k], down[order[k]], up[order[k]]
		}
	' "$_ct"
}
