'use strict';
'require view';
'require form';
'require fs';
'require uci';

/* SysMon — Pengaturan: aktif/nonaktif, interval refresh, dan pilihan
   interface yang ditampilkan (checkbox dari daftar interface nyata). */
return view.extend({
	load: function() {
		return Promise.all([
			fs.exec('/usr/libexec/sysmon/sysmon-status.sh', []).then(function(res) {
				var out = (typeof res === 'string') ? res : (res.stdout || '');
				try {
					var st = JSON.parse(out);
					return st.all_interfaces || [];
				} catch (e) {
					return [];
				}
			}).catch(function() { return []; }),
			uci.load('sysmon')
		]);
	},

	render: function(data) {
		var allIfaces = data[0] || [];
		var selected = uci.get('sysmon', 'interfaces', 'show') || [];
		if (!Array.isArray(selected))
			selected = [selected];

		/* Sertakan juga pilihan tersimpan yang interface-nya sedang
		   tidak ada, supaya tidak hilang diam-diam saat disimpan. */
		selected.forEach(function(name) {
			if (allIfaces.indexOf(name) < 0)
				allIfaces.push(name);
		});

		var m, s, o;

		m = new form.Map('sysmon', _('SysMon — Pengaturan'),
			_('Monitor simpel pengganti luci-app-netdata: trafik, CPU, RAM real-time, ' +
			  'plus pemakaian data harian / 7 hari / bulanan per interface.'));

		s = m.section(form.NamedSection, 'global', 'global', _('Pengaturan umum'));

		o = s.option(form.Flag, 'enabled', _('Aktif'));
		o.default = '1';
		o.description = _('Snapshot pemakaian data tiap menit. Nonaktif = riwayat berhenti dicatat (halaman status tetap bisa dibuka).');

		o = s.option(form.Value, 'refresh_interval', _('Interval refresh (detik)'));
		o.datatype = 'uinteger';
		o.default = '2';
		o.description = _('Seberapa sering halaman status memperbarui data (1–60 detik).');
		o.validate = function(sectionId, value) {
			var n = parseInt(value, 10);
			if (isNaN(n) || n < 1 || n > 60)
				return _('Isi angka 1 sampai 60.');
			return true;
		};

		s = m.section(form.NamedSection, 'interfaces', 'interfaces', _('Interface'));

		o = s.option(form.MultiValue, 'show', _('Interface yang ditampilkan'));
		o.widget = 'checkbox';
		o.description = _('Centang interface yang mau ditampilkan di halaman status. ' +
			'Tidak ada yang dicentang = tampilkan semua interface (kecuali lo).');
		allIfaces.forEach(function(name) {
			o.value(name, name);
		});

		return m.render();
	}
});
