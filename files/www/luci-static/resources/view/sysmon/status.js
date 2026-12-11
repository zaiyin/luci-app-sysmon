'use strict';
'require view';
'require fs';
'require poll';

/* SysMon — monitor simpel: CPU, RAM, load, uptime, trafik per interface
   (rate real-time + pemakaian hari ini / 7 hari / bulan ini) dan daftar
   client terhubung (DHCP leases + neighbor table; MAC acak ditandai)
   lengkap dengan kecepatan real-time dan pemakaian data per sesi konek
   (conntrack accounting per IP). Semua nilai dari sysmon-status.sh.
   Tampilan kartu terang & sederhana. */
return view.extend({
	load: function() {
		return this.fetchStatus();
	},

	fetchStatus: function() {
		return fs.exec('/usr/libexec/sysmon/sysmon-status.sh', []).then(function(res) {
			var out = (typeof res === 'string') ? res : (res.stdout || '');
			try {
				return JSON.parse(out);
			} catch (e) {
				return { error: out || _('Gagal membaca status') };
			}
		}).catch(function(err) {
			return { error: String((err && err.message) || err) };
		});
	},

	formatBytes: function(n) {
		n = Number(n) || 0;
		var units = ['B', 'KB', 'MB', 'GB', 'TB'];
		var i = 0;
		while (n >= 1024 && i < units.length - 1) {
			n /= 1024;
			i++;
		}
		return (i === 0 ? String(Math.round(n)) : n.toFixed(1)) + ' ' + units[i];
	},

	formatRate: function(n) {
		return this.formatBytes(n) + '/s';
	},

	formatUptime: function(sec) {
		sec = parseInt(sec, 10) || 0;
		var d = Math.floor(sec / 86400);
		var h = Math.floor((sec % 86400) / 3600);
		var m = Math.floor((sec % 3600) / 60);
		if (d > 0)
			return d + ' hari ' + h + ' jam ' + m + ' mnt';
		if (h > 0)
			return h + ' jam ' + m + ' mnt';
		return m + ' mnt';
	},

	card: function(label, value, sub, percent) {
		var children = [
			E('div', { 'style': 'font-size:11.5px;text-transform:uppercase;letter-spacing:.6px;color:#5d6b7a' }, label),
			E('div', { 'style': 'font-size:22px;font-weight:700;color:#1d2733;margin:.15rem 0' }, value)
		];
		if (percent != null) {
			var p = Math.max(0, Math.min(100, Number(percent) || 0));
			children.push(E('div', {
				'style': 'height:8px;border-radius:4px;background:#e4e9ee;overflow:hidden;margin:.35rem 0'
			}, E('div', {
				'style': 'height:100%;width:' + p.toFixed(1) + '%;background:' +
					(p >= 90 ? '#c0392b' : (p >= 70 ? '#e67e22' : '#1668b4'))
			})));
		}
		if (sub)
			children.push(E('div', { 'style': 'font-size:12.5px;color:#5d6b7a' }, sub));
		return E('div', {
			'style': 'border:1px solid #e4e9ee;border-radius:6px;padding:.8rem .9rem;background:#fff'
		}, children);
	},

	ifaceCard: function(iface) {
		var self = this;
		var u = iface.usage || {};
		var rows = [
			[_('Hari ini'), u.today_rx, u.today_tx],
			[_('7 hari terakhir'), u.week_rx, u.week_tx],
			[_('Bulan ini'), u.month_rx, u.month_tx]
		];
		var tableRows = [
			E('tr', {}, [
				E('th', { 'style': 'text-align:left;padding:.3rem .4rem;color:#5d6b7a;font-weight:600' }, _('Periode')),
				E('th', { 'style': 'text-align:right;padding:.3rem .4rem;color:#5d6b7a;font-weight:600' }, '↓ RX'),
				E('th', { 'style': 'text-align:right;padding:.3rem .4rem;color:#5d6b7a;font-weight:600' }, '↑ TX'),
				E('th', { 'style': 'text-align:right;padding:.3rem .4rem;color:#5d6b7a;font-weight:600' }, _('Total'))
			])
		];
		rows.forEach(function(r) {
			tableRows.push(E('tr', {}, [
				E('td', { 'style': 'padding:.3rem .4rem;color:#1d2733' }, r[0]),
				E('td', { 'style': 'text-align:right;padding:.3rem .4rem' }, self.formatBytes(r[1])),
				E('td', { 'style': 'text-align:right;padding:.3rem .4rem' }, self.formatBytes(r[2])),
				E('td', { 'style': 'text-align:right;padding:.3rem .4rem;font-weight:600' },
					self.formatBytes((Number(r[1]) || 0) + (Number(r[2]) || 0)))
			]));
		});

		return E('div', {
			'style': 'border:1px solid #e4e9ee;border-left:4px solid ' +
				(iface.is_up ? '#1e8e4f' : '#c0392b') +
				';border-radius:6px;padding:.8rem .9rem;background:#fff'
		}, [
			E('div', { 'style': 'display:flex;align-items:center;gap:.5rem;flex-wrap:wrap' }, [
				E('h3', { 'style': 'margin:0;font-size:16px;color:#1d2733' }, iface.name),
				E('span', {
					'style': 'display:inline-block;font-size:11px;font-weight:700;padding:.12rem .5rem;' +
						'border-radius:20px;' + (iface.is_up
							? 'background:#e2f4e9;color:#1e8e4f'
							: 'background:#fbe7e4;color:#c0392b')
				}, iface.is_up ? 'UP' : 'DOWN')
			]),
			E('div', { 'style': 'display:flex;gap:1.2rem;flex-wrap:wrap;margin:.55rem 0;font-size:14px;color:#1d2733' }, [
				E('span', {}, '↓ ' + this.formatRate(iface.rx_rate)),
				E('span', {}, '↑ ' + this.formatRate(iface.tx_rate)),
				E('span', { 'style': 'color:#5d6b7a;font-size:12.5px' },
					_('Total sejak boot: ') + '↓ ' + this.formatBytes(iface.rx_bytes) +
					' · ↑ ' + this.formatBytes(iface.tx_bytes))
			]),
			E('table', { 'style': 'width:100%;border-collapse:collapse;font-size:13px' }, tableRows)
		]);
	},

	formatDuration: function(sec) {
		sec = parseInt(sec, 10);
		if (isNaN(sec) || sec < 0)
			return '—';
		var d = Math.floor(sec / 86400);
		var h = Math.floor((sec % 86400) / 3600);
		var m = Math.floor((sec % 3600) / 60);
		if (d > 0)
			return d + 'h ' + h + 'j';
		if (h > 0)
			return h + 'j ' + m + 'm';
		if (m > 0)
			return m + 'm';
		return '<1m';
	},

	clientsTable: function(clients, acct, nowTs) {
		if (!clients || clients.length === 0)
			return E('p', { 'style': 'color:#5d6b7a' },
				_('Tidak ada client terhubung terdeteksi.'));

		var self = this;
		var th = 'text-align:left;padding:.35rem .45rem;color:#5d6b7a;font-weight:600;white-space:nowrap';
		var td = 'padding:.35rem .45rem;color:#1d2733;white-space:nowrap';
		var rows = [E('tr', {}, [
			E('th', { 'style': th }, _('Hostname')),
			E('th', { 'style': th }, 'IP'),
			E('th', { 'style': th }, 'MAC'),
			E('th', { 'style': th }, _('Interface')),
			E('th', { 'style': th }, _('Kecepatan')),
			E('th', { 'style': th }, _('Pemakaian sesi')),
			E('th', { 'style': th }, _('Lama konek')),
			E('th', { 'style': th }, _('Status'))
		])];

		clients.forEach(function(c) {
			var macCell = [E('span', {
				'style': 'font-family:monospace;font-size:12.5px'
			}, c.mac || '—')];
			if (c.mac_random)
				macCell.push(E('span', {
					'style': 'display:inline-block;margin-left:.4rem;font-size:11px;' +
						'font-weight:700;padding:.1rem .45rem;border-radius:20px;' +
						'background:#fdf0dc;color:#b26a00',
					'title': _('MAC acak (private/random MAC) — perangkat bisa ' +
						'berganti MAC, jadi terlihat sebagai perangkat baru')
				}, _('acak')));

			var status = {
				reachable: [_('Aktif'), 'background:#e2f4e9;color:#1e8e4f'],
				stale: [_('Lama'), 'background:#fdf0dc;color:#b26a00'],
				lease: [_('Sewa DHCP'), 'background:#e4e9ee;color:#5d6b7a']
			}[c.state] || [c.state || '—', 'background:#e4e9ee;color:#5d6b7a'];

			var rateCell = (c.rate_down == null && c.rate_up == null)
				? '—'
				: '↓ ' + self.formatRate(c.rate_down || 0) +
					'  ↑ ' + self.formatRate(c.rate_up || 0);
			var sessCell = (c.sess_down == null && c.sess_up == null)
				? '—'
				: '↓ ' + self.formatBytes(c.sess_down || 0) +
					'  ↑ ' + self.formatBytes(c.sess_up || 0);
			var durCell = (c.session_start == null)
				? '—'
				: self.formatDuration((nowTs || 0) - c.session_start);

			rows.push(E('tr', { 'style': 'border-top:1px solid #eef2f5' }, [
				E('td', { 'style': td + ';font-weight:600' }, c.hostname || '—'),
				E('td', { 'style': td + ';font-family:monospace;font-size:12.5px' }, c.ip || '—'),
				E('td', { 'style': td }, macCell),
				E('td', { 'style': td }, c.dev || '—'),
				E('td', { 'style': td }, rateCell),
				E('td', { 'style': td }, sessCell),
				E('td', { 'style': td }, durCell),
				E('td', { 'style': td }, E('span', {
					'style': 'display:inline-block;font-size:11px;font-weight:700;' +
						'padding:.12rem .5rem;border-radius:20px;' + status[1]
				}, status[0]))
			]));
		});

		var note = acct
			? _('Pemakaian sesi dihitung sejak client pertama terlihat sampai ' +
				'terakhir terlihat (sampling tiap menit, jadi aproksimasi — flow ' +
				'pendek bisa terlewat). MAC acak yang berputar = sesi baru.')
			: _('Accounting conntrack (nf_conntrack_acct) nonaktif — kecepatan ' +
				'dan pemakaian per client tidak tersedia.');

		return E('div', {}, [
			E('div', { 'style': 'overflow-x:auto' },
				E('table', { 'style': 'width:100%;border-collapse:collapse;font-size:13px' }, rows)),
			E('p', { 'style': 'color:#5d6b7a;font-size:12px;margin:.6rem 0 0' }, note)
		]);
	},

	render: function(data) {
		var self = this;
		var container = E('div', { 'class': 'cbi-map' }, [
			E('h2', { 'name': 'content' }, _('SysMon — Monitor Sistem & Trafik')),
			E('div', { 'id': 'sysmon-note', 'style': 'margin-bottom:.8rem;color:#5d6b7a' }, ''),
			E('div', { 'class': 'cbi-section' }, [
				E('div', {
					'id': 'sysmon-cards',
					'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:.8rem'
				}, E('p', {}, _('Memuat…')))
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Trafik per Interface')),
				E('div', {
					'id': 'sysmon-ifaces',
					'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));gap:.8rem'
				}, E('p', {}, _('Memuat…')))
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', { 'id': 'sysmon-clients-title' }, _('Client Terhubung')),
				E('div', {
					'id': 'sysmon-clients',
					'style': 'border:1px solid #e4e9ee;border-radius:6px;' +
						'padding:.8rem .9rem;background:#fff'
				}, E('p', {}, _('Memuat…')))
			])
		]);

		this.update(container, data);

		var interval = parseInt(data && data.refresh_interval, 10) || 2;
		if (interval < 1) interval = 1;
		if (interval > 60) interval = 60;
		poll.add(function() {
			return self.fetchStatus().then(function(st) {
				self.update(container, st);
			});
		}, interval);

		return container;
	},

	update: function(container, data) {
		var cardsEl = container.querySelector('#sysmon-cards');
		var ifacesEl = container.querySelector('#sysmon-ifaces');
		var noteEl = container.querySelector('#sysmon-note');
		if (!cardsEl || !ifacesEl)
			return;

		if (!data || data.error) {
			noteEl.textContent = _('Tidak dapat membaca status: ') +
				((data && data.error) || _('kesalahan tidak diketahui'));
			return;
		}

		noteEl.textContent = data.enabled
			? _('Pemakaian data dicatat tiap menit. Riwayat mulai terhitung sejak SysMon dipasang.')
			: _('SysMon nonaktif — snapshot pemakaian data berhenti. Aktifkan di Pengaturan.');

		var cpu = data.cpu || {};
		var mem = data.memory || {};
		cardsEl.textContent = '';
		cardsEl.appendChild(this.card(_('CPU'),
			(Number(cpu.percent) || 0).toFixed(1) + ' %',
			_('Load: ') + [cpu.load1, cpu.load5, cpu.load15].join(' · '),
			cpu.percent));
		cardsEl.appendChild(this.card(_('RAM'),
			(Number(mem.percent) || 0).toFixed(1) + ' %',
			this.formatBytes((mem.used_kb || 0) * 1024) + ' / ' +
				this.formatBytes((mem.total_kb || 0) * 1024) +
				_(' terpakai · bebas ') + this.formatBytes((mem.available_kb || 0) * 1024),
			mem.percent));
		cardsEl.appendChild(this.card(_('Uptime'),
			this.formatUptime(cpu.uptime),
			_('Sejak router menyala'), null));

		ifacesEl.textContent = '';
		var ifaces = data.interfaces || [];
		if (ifaces.length === 0) {
			ifacesEl.appendChild(E('p', {},
				_('Tidak ada interface yang ditampilkan. Cek Pengaturan → Interface yang ditampilkan.')));
		} else {
			for (var i = 0; i < ifaces.length; i++)
				ifacesEl.appendChild(this.ifaceCard(ifaces[i]));
		}

		var clientsEl = container.querySelector('#sysmon-clients');
		var clientsTitle = container.querySelector('#sysmon-clients-title');
		if (clientsEl) {
			var clients = data.clients || [];
			var count = (typeof data.clients_count === 'number')
				? data.clients_count : clients.length;
			if (clientsTitle)
				clientsTitle.textContent = _('Client Terhubung') + ' (' + count + ')';
			clientsEl.textContent = '';
			clientsEl.appendChild(this.clientsTable(clients, data.acct, data.timestamp));
		}
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
