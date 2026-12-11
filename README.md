# luci-app-sysmon

Monitor sistem & trafik yang ringan dan simpel untuk OpenWrt — alternatif
`luci-app-netdata` tanpa netdata dan tanpa vnstat. Hanya memakai `/proc`,
awk, jq, rpcd, dan cron.

Target: **semua OpenWrt dan semua arsitektur** — isinya hanya shell, JS,
dan JSON (tanpa kode terkompilasi), jadi satu paket cukup untuk semua:
`.ipk` untuk OpenWrt 23.05/24.10 (opkg) dan `.apk` untuk OpenWrt 25.12+
(apk). Paket hasil build CI ada di halaman
[Releases](https://github.com/zaiyin/luci-app-sysmon/releases).

## Isi

- **Status real-time** (LuCI: *Status → SysMon → Status*):
  - CPU % (dari dua sampel `/proc/stat`), load average 1/5/15, uptime.
  - RAM: persen terpakai, terpakai/total, bebas (dari `/proc/meminfo`).
  - Per interface: rate ↓ RX / ↑ TX real-time (byte/detik, dihitung dari
    dua sampel counter berjarak ±0,2 detik), total sejak boot, status UP/DOWN.
  - Tabel pemakaian data per interface: **hari ini**, **7 hari terakhir**,
    **bulan ini** — masing-masing RX, TX, dan total.
  - **Client terhubung**: hostname, IP, MAC, interface, status
    (**Aktif** = neighbor reachable, **Lama** = neighbor stale,
    **Sewa DHCP** = hanya ada di DHCP leases), **kecepatan real-time**
    ↓/↑ per client, **pemakaian data sesi** ↓/↑ sejak konek, dan
    **lama konek**. Sumber daftarnya gabungan `/tmp/dhcp.leases` +
    tabel neighbor (`ip neigh`, fallback `/proc/net/arp`), digabung
    per MAC; trafiknya dari conntrack accounting per IP (lihat
    "Kecepatan & pemakaian sesi per client").
- **Pengaturan** (LuCI: *Status → SysMon → Pengaturan*):
  - Aktif/nonaktif snapshot pemakaian data.
  - Interval refresh halaman status (1–60 detik, default 2).
  - Pilihan interface yang ditampilkan (checkbox dari daftar interface
    yang ada). Tidak ada yang dicentang = tampilkan semua kecuali `lo`.

Dependensi paket: `luci-base`, `rpcd`, `jq` (sudah ada di OpenWrt).

## Install

Ambil paket dari halaman
[Releases](https://github.com/zaiyin/luci-app-sysmon/releases), lalu:

OpenWrt 23.05 / 24.10 (opkg, file `.ipk`):

```sh
opkg install luci-app-sysmon_1.0.0-r3-openwrt24.10_all.ipk
```

OpenWrt 25.12+ (apk, file `.apk`):

```sh
apk add --allow-untrusted luci-app-sysmon-1.0.0-r3-openwrt25.12_noarch.apk
```

Paket tidak ditandatangani kunci resmi OpenWrt, karena itu perlu
`--allow-untrusted` di 25.12+.

Setelah install, service langsung aktif (read-only monitoring): cron
snapshot tiap menit dipasang dan baseline pemakaian data dicatat.
Buka LuCI → *Status → SysMon*.

## Client terhubung & MAC acak

Banyak HP/laptop memakai **MAC acak** (private/random MAC) demi privasi:
MAC yang terlihat router berganti-ganti (mis. tiap reconnect atau berkala).
Akibatnya router — dan aplikasi apa pun di router — melihat perangkat yang
sama sebagai **perangkat baru** setiap MAC-nya berputar. Tidak ada cara
pasti dari sisi router untuk tahu itu perangkat yang sama.

Yang dilakukan SysMon:

- MAC acak **ditandai badge "acak"**, dikenali dari bit
  *locally-administered* (digit hex kedua oktet pertama termasuk
  `2`, `6`, `a`, atau `e`, mis. `02:…`, `06:…`, `0a:…`, `12:…`).
- **Hostname dari DHCP** ditampilkan bila perangkat mengirimnya, jadi
  perangkat biasanya tetap bisa dikenali dari namanya meski MAC berubah.
- Pemakaian per client dicatat **per sesi konek** (sejak pertama
  terlihat sampai putus), bukan riwayat jangka panjang per perangkat:
  dengan MAC yang berputar, tiap MAC baru adalah sesi baru dan totalnya
  mulai dari nol lagi. Riwayat harian/mingguan/bulanan tetap per
  interface (akurat apa pun MAC client-nya).

Kalau ingin identitas perangkat stabil di jaringan rumah, matikan MAC acak
**khusus untuk SSID rumah** di perangkatnya (Android: *Privasi* pada
jaringan Wi-Fi → "Gunakan MAC perangkat"; iPhone: matikan *Private Wi-Fi
Address* untuk jaringan itu; Windows: *Random hardware addresses* → Off
untuk jaringan itu). MAC asli perangkat lalu selalu sama, dan daftar
client jadi konsisten.

## Kecepatan & pemakaian sesi per client

Wi-Fi yang berupa AP terpisah membuat client terlihat sebagai IP LAN
biasa di router ini, jadi trafik per client dihitung **per IP** dari
`/proc/net/nf_conntrack`: byte arah *orig* dari client = upload,
byte arah *reply* ke client = download (flow LAN-ke-LAN ikut terhitung
dua arah dengan benar; IPv4 dan IPv6 sama-sama diparse).

- **Kecepatan real-time**: backend menyimpan jumlah byte per IP dari
  poll sebelumnya di `/tmp/sysmon-client-sample.tsv`; rate = selisih
  dibagi selang antar-poll. Poll pertama (atau cache basi >60 detik)
  menampilkan `—` (baseline saja). Rate dibatasi 1,25 GB/detik.
- **Pemakaian sesi**: snapshot cron tiap menit merawat state per MAC di
  `/etc/sysmon/clients.tsv` (mulai sesi, terakhir terlihat, total
  ↓/↑, baseline jumlah conntrack). Client baru mulai dari total 0
  dengan baseline jumlah saat itu (byte flow yang sudah jalan sebelum
  client terlihat tidak dihitung). Tidak terlihat **>10 menit** =
  sesi berakhir dan state dibuang; muncul lagi = sesi baru. State
  dihapus saat boot (counter conntrack reset saat reboot).
- Jumlah byte conntrack per IP **turun** setiap flow kedaluwarsa, jadi
  saat jumlah turun delta dianggap 0 dan baseline diulang — total sesi
  tidak menggelembung saat client idle, tapi flow pendek yang membuka
  dan menutup di antara dua snapshot semenit bisa terlewat sebagian.
  Angkanya aproksimasi sampling, bukan akuntansi presisi.
- "Konek" artinya **sebagaimana terlihat router**: sejak pertama ada di
  DHCP leases/tabel neighbor sampai terakhir terlihat. Client idle yang
  lease DHCP-nya masih berlaku tetap dianggap satu sesi.
- **Flow offloading** (nft flowtable / hardware offload) melewati
  conntrack accounting: bila aktif, kecepatan dan pemakaian per client
  akan **jauh lebih kecil dari sebenarnya**. Matikan offload bila angka
  per client penting.
- Butuh `net.netfilter.nf_conntrack_acct=1` supaya conntrack mencatat
  byte per flow. Init script SysMon **menyalakannya** bila masih 0 dan
  mempersistnya lewat `/etc/sysctl.d/99-sysmon.conf` (dicatat ke log).
  Stop service tidak mematikannya lagi; file sysctl.d dihapus saat
  paket di-uninstall. Bila accounting tetap mati, kolom kecepatan dan
  pemakaian sesi menampilkan `—` dan ada catatan di bawah tabel.

## Cara kerja riwayat pemakaian data

- `sysmon-snapshot.sh` dijalankan cron **tiap menit**. Ia membaca counter
  rx/tx tiap interface dari `/proc/net/dev`, menghitung selisih (delta)
  terhadap counter terakhir, lalu menambahkan delta ke bucket tanggal
  hari ini.
- Store persisten (selamat reboot) di `/etc/sysmon/`:
  - `usage.tsv` — `YYYY-MM-DD iface rx_bytes tx_bytes` per hari per interface.
  - `last.tsv` — counter terakhir per interface.
- **Run pertama** untuk satu interface hanya menjadikan counter saat itu
  sebagai baseline (delta 0), supaya seluruh trafik sejak boot tidak
  masuk ke bucket hari ini. Artinya riwayat mulai terhitung sejak
  SysMon dipasang/dinyalakan.
- **Counter reset** (counter sekarang lebih kecil dari terakhir, mis.
  reboot atau interface dibuat ulang): delta dianggap sebesar counter
  sekarang. Trafik pada menit reset sebelum counter nol hilang
  (aproksimasi, tidak dihitung dobel).
- **Mingguan** = jumlah **7 hari terakhir** (termasuk hari ini), bukan
  minggu kalender ISO. **Bulanan** = jumlah **bulan kalender berjalan**.
- **Retensi**: 62 bucket tanggal terakhir; yang lebih tua dibuang otomatis.

## Konfigurasi (UCI `/etc/config/sysmon`)

```
config global 'global'
	option enabled '1'
	option refresh_interval '2'

config interfaces 'interfaces'
	list show 'br-lan'
	list show 'wwan0'
```

`list show` kosong/tidak ada = tampilkan semua interface kecuali `lo`.

## Batasan yang diketahui

- Rate real-time adalah hasil sampling dua counter berjarak ±0,2 detik
  tiap refresh — cukup untuk tampilan, bukan pengukuran presisi.
- Riwayat hanya seakurat snapshot per menit: trafik pada menit saat
  router mati/reset counter bisa hilang sebagian (lihat aproksimasi reset).
- Interface yang baru muncul mulai dicatat dari baseline saat pertama
  terlihat snapshot.
- Bucket harian mengikuti tanggal lokal router; pastikan jam router benar
  (NTP) supaya batas hari/bulan tepat.
- Kecepatan/pemakaian per client adalah aproksimasi sampling conntrack
  (lihat seksi di atas): flow pendek antar-snapshot bisa terlewat, flow
  offloading membuat angka jauh di bawah sebenarnya, MAC acak memecah
  sesi, dan reboot mereset semua sesi.

## Build

Build resmi lewat GitHub Actions (`.github/workflows/build.yml`): job tes
(`sh -n`, `node --check`, `test/test-sysmon.sh`), lalu matrix SDK resmi
OpenWrt (`openwrt/gh-action-sdk`) untuk 23.05.5 dan 24.10.2 (menghasilkan
`.ipk` arch `all`) serta 25.12.6 (menghasilkan `.apk` arch `noarch`).
Push tag `v*` melampirkan hasilnya ke GitHub Release.

Build lokal tanpa SDK (hanya `.apk` untuk 25.12+, butuh Go):

```sh
scripts/build-apk.sh
```

Menghasilkan `luci-app-sysmon_1.0.0-3_x86_64.apk` (di dalam paket:
`luci-app-sysmon 1.0.0-r3`). Build memverifikasi `sh -n`, `node --check`
(bila node ada), JSON menu/ACL, dan isi paket (VERIFY OK). `Makefile`
adalah Makefile paket OpenWrt standar untuk build via SDK.

## Tes

```sh
test/test-sysmon.sh
```

Menguji logika delta snapshot (termasuk counter reset dan run pertama),
agregasi harian/7 hari/bulanan, filter interface, daftar client terhubung
(gabungan leases + neighbor, MAC acak, client lease-only, entri
INCOMPLETE dilewati, fallback `/proc/net/arp`), kecepatan + pemakaian
sesi per client (agregasi conntrack dua arah termasuk LAN-ke-LAN dan
IPv6, rate dari cache sampel, jumlah turun saat flow kedaluwarsa, sesi
berakhir >10 menit, MAC berputar = sesi baru, accounting mati), dan
output JSON status dengan data `/proc` palsu.
