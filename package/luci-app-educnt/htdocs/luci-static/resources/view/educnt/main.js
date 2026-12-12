'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require rpc';
'require dom';
'require poll';
'require network';
'require firewall';
'require tools.widgets as widgets';

var DEFAULT_PORTAL = 'https://xyw.hainanu.edu.cn';
var POLL_INTERVAL = 15;
var LOG_LINES = 200;

var callStatus = rpc.declare({
	object: 'luci.educnt',
	method: 'status',
	expect: {}
});

var callAction = rpc.declare({
	object: 'luci.educnt',
	method: 'action',
	params: [ 'op', 'iface' ],
	expect: {}
});

var callApply = rpc.declare({
	object: 'luci.educnt',
	method: 'apply',
	expect: {}
});

var callLog = rpc.declare({
	object: 'luci.educnt',
	method: 'log',
	params: [ 'lines' ],
	expect: {}
});

var callClearLog = rpc.declare({
	object: 'luci.educnt',
	method: 'clear_log',
	expect: {}
});

var callUciCommit = rpc.declare({
	object: 'uci',
	method: 'commit',
	params: [ 'config' ],
	reject: true
});

function isExcludedProtocol(proto) {
	return proto === 'dhcpv6' ||
		proto === '6in4' ||
		proto === '6to4' ||
		proto === '6rd' ||
		proto === 'dslite';
}

function isAuthCandidateNetwork(net) {
	if (!net)
		return false;

	var name = net.getName();
	if (!name || name === 'loopback' || name === 'lan')
		return false;

	var proto = (typeof net.getProtocol === 'function') ? (net.getProtocol() || '') : '';
	if (isExcludedProtocol(proto))
		return false;

	return true;
}

function suggestDefaultWanInterfaces(networks, zones) {
	var netMap = {};
	var candidates = [];

	(networks || []).forEach(function(net) {
		var name = net.getName();
		netMap[name] = net;
		if (isAuthCandidateNetwork(net))
			candidates.push(name);
	});

	var wanZone = null;
	(zones || []).forEach(function(zone) {
		if (!wanZone && zone.getName() === 'wan')
			wanZone = zone;
	});

	if (wanZone) {
		var suggested = [];
		L.toArray(wanZone.getNetworks()).forEach(function(name) {
			var net = netMap[name];
			if (net && isAuthCandidateNetwork(net) && suggested.indexOf(name) === -1)
				suggested.push(name);
		});
		if (suggested.length > 0)
			return suggested;
	}

	if (candidates.length > 0)
		return candidates;

	return [ 'wan' ];
}

function configureNetworkSelect(o, networks) {
	o.multiple = true;
	o.nocreate = true;
	o.exclude = 'lan';
	o.rmempty = false;

	o.filter = function(section_id, value) {
		if (!value || value === 'loopback' || value === 'lan')
			return false;

		var list = this.networks || networks || [];
		for (var i = 0; i < list.length; i++) {
			if (list[i].getName() === value)
				return isAuthCandidateNetwork(list[i]);
		}

		return true;
	};

	o.write = function(section_id, formvalue) {
		var list = L.toArray(formvalue)
			.map(function(v) { return String(v).trim(); })
			.filter(Boolean);

		return this.map.data.set(
			this.uciconfig || this.section.uciconfig || this.map.config,
			this.ucisection || section_id,
			this.ucioption || this.option,
			list
		);
	};

	return o;
}

function validatePortal(section_id, value) {
	var v = (value != null) ? String(value).trim() : '';
	if (!v)
		return _('Portal URL is required.');
	if (!/^https:\/\/[A-Za-z0-9][A-Za-z0-9._:-]*(?:\/[^\s'"]*)?$/.test(v))
		return _('Portal URL must start with https:// and contain a valid host.');
	return true;
}

function validateTime(section_id, value) {
	var v = (value != null) ? String(value).trim() : '';
	if (!/^([01][0-9]|2[0-3]):[0-5][0-9]$/.test(v))
		return _('Enter a valid 24-hour time in HH:MM format (e.g. 04:30).');
	return true;
}

function formatBytes(val) {
	if (val == null || val === '')
		return '-';

	var n = Number(val);
	if (isNaN(n) || n < 0)
		return String(val);

	var units = [ 'B', 'KiB', 'MiB', 'GiB', 'TiB' ];
	var idx = 0;
	while (n >= 1024 && idx < units.length - 1) {
		n /= 1024;
		idx++;
	}

	return (idx === 0 ? String(Math.round(n)) : n.toFixed(2)) + ' ' + units[idx];
}

function makeBadge(text, tone) {
	var styles = {
		success: 'background:rgba(46,160,67,0.16); color:#2ea043; border:1px solid rgba(46,160,67,0.45);',
		warning: 'background:rgba(210,153,34,0.16); color:#d29922; border:1px solid rgba(210,153,34,0.45);',
		danger: 'background:rgba(248,81,73,0.16); color:#f85149; border:1px solid rgba(248,81,73,0.45);',
		neutral: 'background:rgba(139,148,158,0.15); color:inherit; border:1px solid rgba(139,148,158,0.4);'
	};

	return E('span', {
		'style': 'display:inline-block; padding:2px 8px; border-radius:999px; font-size:0.85em; font-weight:600; line-height:1.4; white-space:nowrap; ' + (styles[tone] || styles.neutral)
	}, text);
}

function commitAndApplyEducnt() {
	return uci.changes().then(function(changes) {
		if (changes && Array.isArray(changes.educnt) && changes.educnt.length > 0)
			return callUciCommit('educnt');
		return 0;
	}).then(function() {
		return callApply();
	}).then(function(applyRes) {
		if (ui.changes && typeof ui.changes.init === 'function')
			ui.changes.init();
		return applyRes;
	});
}

function addKeepaliveOptions(s) {
	var o;

	o = s.option(form.Flag, 'enabled', _('Enable Keepalive Daemon'),
		_('Run background keepalive daemon for periodic connectivity checks and scheduled re-authentication.'));
	o.default = '1';
	o.rmempty = false;

	o = s.option(form.Value, 'check_interval', _('Check Interval (minutes)'),
		_('Interval between periodic connectivity checks. Set to 0 to disable periodic checks.'));
	o.default = '30';
	o.placeholder = '30';
	o.datatype = 'uinteger';
	o.rmempty = false;
	o.retain = true;
	o.depends('enabled', '1');

	o = s.option(form.Value, 'retry_count', _('Failure Retry Count'),
		_('Maximum consecutive login retry attempts when an interface is detected offline.'));
	o.default = '5';
	o.placeholder = '5';
	o.datatype = 'range(1,20)';
	o.rmempty = false;
	o.retain = true;
	o.depends('enabled', '1');

	o = s.option(form.Flag, 'hotplug_check', _('Auto-auth on Interface Events'),
		_('Automatically check and authenticate on interface up (ifup) and mwan3 disconnect events.'));
	o.default = '1';
	o.rmempty = false;

	o = s.option(form.Flag, 'reauth_enabled', _('Daily Scheduled Re-auth'),
		_('Proactively logout and re-login once daily to avoid session timeouts.'));
	o.default = '1';
	o.rmempty = false;
	o.retain = true;
	o.depends('enabled', '1');

	o = s.option(form.Value, 'reauth_time', _('Daily Re-auth Time (HH:MM)'),
		_('24-hour time format, e.g. 04:30.'));
	o.default = '04:30';
	o.placeholder = '04:30';
	o.rmempty = false;
	o.retain = true;
	o.validate = validateTime;
	o.depends({ enabled: '1', reauth_enabled: '1' });
}

function formatCodeMessage(code) {
	if (code == null || code === '')
		return '';

	switch (String(code)) {
	case 'login_ok':
		return _('Login successful');
	case 'login_failed':
		return _('Login failed');
	case 'already_online':
		return _('Already online');
	case 'logout_ok':
		return _('Logged out');
	case 'logout_failed':
		return _('Logout failed');
	case 'reauth_ok':
		return _('Re-authentication successful');
	case 'reauth_failed':
		return _('Re-authentication failed');
	case 'verify_online_failed':
		return _('Online verification failed');
	case 'no_device':
		return _('Device not found');
	case 'no_ipv4':
		return _('No IPv4 address');
	case 'get_challenge_failed':
		return _('Failed to get portal challenge');
	case 'request_failed':
		return _('Portal request failed');
	case 'query_failed':
		return _('Status query failed');
	case 'not_online_error':
		return _('Not logged in');
	case 'offline':
		return _('Offline');
	case 'invalid_portal':
		return _('Invalid portal URL (must start with https://)');
	case 'not_configured':
	case 'missing_credentials':
		return _('Credentials not configured');
	case 'unknown_interface':
	case 'no_matching_interface':
	case 'interface_not_found':
		return _('No matching interface configured');
	case 'unknown_action':
	case 'unknown_option':
	case 'unknown action':
		return _('Unknown operation');
	default:
		return String(code);
	}
}

function formatActionSummary(res) {
	if (!res)
		return E('p', _('No response from backend.'));

	if (res.error)
		return E('p', formatCodeMessage(res.error));

	var items = Array.isArray(res.items) ? res.items : [];
	if (items.length === 0)
		return E('p', _('Operation completed.'));

	var list = E('ul', { 'style': 'margin:4px 0 0 18px; padding:0;' });
	items.forEach(function(item) {
		var label = item.iface || '-';
		if (item.ip)
			label += ' (' + item.ip + ')';

		var statusText = item.success ? _('Success') : _('Failed');
		var msgText = formatCodeMessage(item.message);
		var msg = msgText ? (' - ' + msgText) : '';
		list.appendChild(E('li', {}, [
			E('strong', label + ': '),
			statusText + msg
		]));
	});

	return list;
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(uci.load('educnt')),
			L.resolveDefault(callStatus(), {}),
			L.resolveDefault(network.getNetworks(), []),
			L.resolveDefault(firewall.getZones(), [])
		]);
	},

	isConfigured: function() {
		var user = uci.get('educnt', 'main', 'username');
		var pass = uci.get('educnt', 'main', 'password');
		return !!(user && String(user).trim() !== '' && pass != null && String(pass) !== '');
	},

	updateSetupBanner: function() {
		if (!this.setupBannerEl)
			return;

		this.setupBannerEl.style.display = this.isConfigured() ? 'none' : 'flex';
	},

	renderServiceBadges: function(status) {
		var service = (status && status.service) ? status.service : {};
		var running = !!service.running;
		var enabled = !!(status && status.enabled);
		var keepaliveEnabled = (uci.get('educnt', 'keepalive', 'enabled') !== '0');
		var portal = (status && status.portal) || uci.get('educnt', 'main', 'portal') || DEFAULT_PORTAL;

		var daemonBadge;
		if (running) {
			var runLabel = service.pid
				? _('Keepalive Daemon: Running (PID %d)').format(service.pid)
				: _('Keepalive Daemon: Running');
			daemonBadge = makeBadge(runLabel, 'success');
		} else if (enabled && keepaliveEnabled && this.isConfigured()) {
			daemonBadge = makeBadge(_('Keepalive Daemon: Not Running'), 'warning');
		} else {
			daemonBadge = makeBadge(_('Keepalive Daemon: Stopped'), 'neutral');
		}

		var portalBadge = makeBadge(_('Portal: %s').format(portal), 'neutral');

		return E('div', {
			'style': 'display:flex; flex-wrap:wrap; align-items:center; gap:8px;'
		}, [ daemonBadge, portalBadge ]);
	},

	updateStatusUI: function(status) {
		if (this.serviceBadgeEl)
			dom.content(this.serviceBadgeEl, this.renderServiceBadges(status));

		if (!this.statusTableEl)
			return;

		var items = (status && Array.isArray(status.items)) ? status.items : [];
		var rows = items.map(L.bind(function(item) {
			var statusCell;
			if (!item.up) {
				statusCell = makeBadge(_('Link Down'), 'neutral');
			} else if (item.online) {
				statusCell = makeBadge(_('Online'), 'success');
			} else {
				statusCell = makeBadge(_('Offline'), 'danger');
			}

			var statusBox = [ statusCell ];
			if (item.error) {
				statusBox.push(E('div', {
					'style': 'font-size:0.85em; opacity:0.8; margin-top:3px;'
				}, formatCodeMessage(item.error)));
			}

			var devicesText = (item.online_devices != null && item.online_devices !== '')
				? String(item.online_devices)
				: '-';

			var actions = E('div', {
				'style': 'display:flex; flex-wrap:wrap; gap:4px; justify-content:flex-end;'
			}, [
				E('button', {
					'type': 'button',
					'class': 'btn cbi-button cbi-button-positive',
					'disabled': !item.iface || null,
					'click': ui.createHandlerFn(this, 'handleAction', 'login', item.iface)
				}, _('Login')),
				E('button', {
					'type': 'button',
					'class': 'btn cbi-button cbi-button-action',
					'disabled': !item.iface || null,
					'click': ui.createHandlerFn(this, 'handleAction', 'reauth', item.iface)
				}, _('Reauth')),
				E('button', {
					'type': 'button',
					'class': 'btn cbi-button cbi-button-negative',
					'disabled': !item.iface || null,
					'click': ui.createHandlerFn(this, 'handleAction', 'logout', item.iface)
				}, _('Logout'))
			]);

			return [
				E('span', { 'class': 'ifacebadge' }, item.iface || '-'),
				item.dev || '-',
				item.ip || '-',
				E('div', {}, statusBox),
				formatBytes(item.bytes),
				devicesText,
				actions
			];
		}, this));

		var placeholder = (status && status.error)
			? E('em', _('Status unavailable: %s').format(status.error))
			: E('em', _('No interfaces configured yet. Click Setup Wizard to configure.'));

		cbi_update_table(this.statusTableEl, rows, placeholder);
	},

	refreshStatus: function() {
		return L.resolveDefault(callStatus(), {}).then(L.bind(function(status) {
			this.updateStatusUI(status);
			return status;
		}, this));
	},

	handleAction: function(op, iface) {
		return callAction(op, iface || '').then(L.bind(function(res) {
			var hasError = !!(res && (res.error || (res.fail && res.fail > 0)));
			var tone = hasError ? 'warning' : 'info';
			ui.addNotification(null, formatActionSummary(res), tone);
			return this.refreshStatus();
		}, this)).catch(function(err) {
			ui.addNotification(null, E('p', _('Action failed: %s').format(err.message || err)), 'error');
		});
	},

	refreshLog: function() {
		if (!this.logPreEl)
			return Promise.resolve();

		return callLog(LOG_LINES).then(L.bind(function(res) {
			if (res && res.error) {
				this.logPreEl.textContent = _('Failed to read log: %s').format(res.error);
			} else if (res && res.log) {
				this.logPreEl.textContent = res.log;
				this.logPreEl.scrollTop = this.logPreEl.scrollHeight;
			} else {
				this.logPreEl.textContent = _('Log is empty.');
			}
		}, this)).catch(L.bind(function(err) {
			this.logPreEl.textContent = _('Failed to read log: %s').format(err.message || err);
		}, this));
	},

	handleClearLog: function() {
		return callClearLog().then(L.bind(function(res) {
			if (res && res.ok === false) {
				ui.addNotification(null, E('p', _('Failed to clear log: %s').format(res.error || _('Unknown error'))), 'error');
				return;
			}
			if (this.logPreEl)
				this.logPreEl.textContent = _('Log is empty.');
			ui.addNotification(null, E('p', _('Log cleared.')), 'info');
		}, this)).catch(function(err) {
			ui.addNotification(null, E('p', _('Failed to clear log: %s').format(err.message || err)), 'error');
		});
	},

	renderWizardResults: function(res) {
		var nodes = [];

		if (!res || res.error) {
			return E('div', { 'class': 'alert-message error' },
				_('Authentication test failed: %s').format((res && res.error) ? formatCodeMessage(res.error) : _('Unknown error')));
		}

		var items = Array.isArray(res.items) ? res.items : [];
		var okCount = Number(res.ok || 0);
		var failCount = Number(res.fail || 0);

		if (failCount === 0 && okCount > 0) {
			nodes.push(E('div', { 'class': 'alert-message info', 'style': 'margin-bottom:8px;' },
				_('Configuration saved and applied. All %d interface(s) are authenticated.').format(okCount)));
		} else if (okCount > 0) {
			nodes.push(E('div', { 'class': 'alert-message warning', 'style': 'margin-bottom:8px;' },
				_('Configuration saved and applied. %d succeeded, %d failed.').format(okCount, failCount)));
		} else {
			nodes.push(E('div', { 'class': 'alert-message error', 'style': 'margin-bottom:8px;' },
				_('Configuration saved and applied, but authentication failed (%d failed). Check credentials or portal reachability.').format(failCount || items.length)));
		}

		if (items.length > 0) {
			var tbl = E('table', { 'class': 'table cbi-section-table' }, [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, _('Interface')),
					E('th', { 'class': 'th' }, _('IPv4')),
					E('th', { 'class': 'th' }, _('Result')),
					E('th', { 'class': 'th' }, _('Message'))
				])
			]);

			items.forEach(function(item) {
				var label = item.iface || '-';
				if (item.dev)
					label += ' (' + item.dev + ')';

				tbl.appendChild(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td' }, label),
					E('td', { 'class': 'td' }, item.ip || '-'),
					E('td', { 'class': 'td' }, item.success ? makeBadge(_('Success'), 'success') : makeBadge(_('Failed'), 'danger')),
					E('td', { 'class': 'td' }, formatCodeMessage(item.message) || '-')
				]));
			});

			nodes.push(tbl);
		}

		return E('div', {}, nodes);
	},

	openWizard: function() {
		var self = this;
		var networks = this.networks || [];
		var zones = this.zones || [];

		var configuredIfaces = L.toArray(uci.get('educnt', 'main', 'interface'));
		var initialIfaces = (this.isConfigured() && configuredIfaces.length > 0)
			? configuredIfaces
			: suggestDefaultWanInterfaces(networks, zones);

		var wizardData = {
			account: {
				username: uci.get('educnt', 'main', 'username') || '',
				password: uci.get('educnt', 'main', 'password') || '',
				portal: uci.get('educnt', 'main', 'portal') || DEFAULT_PORTAL,
				ac_id: uci.get('educnt', 'main', 'ac_id') || '1',
				domain: uci.get('educnt', 'main', 'domain') || ''
			},
			interfaces: {
				'interface': initialIfaces
			},
			keepalive: {
				enabled: uci.get('educnt', 'keepalive', 'enabled') || '1',
				check_interval: uci.get('educnt', 'keepalive', 'check_interval') || '30',
				retry_count: uci.get('educnt', 'keepalive', 'retry_count') || '5',
				hotplug_check: uci.get('educnt', 'keepalive', 'hotplug_check') || '1',
				reauth_enabled: uci.get('educnt', 'keepalive', 'reauth_enabled') || '1',
				reauth_time: uci.get('educnt', 'keepalive', 'reauth_time') || '04:30'
			}
		};

		var wm = new form.JSONMap(wizardData);
		var s, o;

		s = wm.section(form.NamedSection, 'account', 'account', _('1. Account & Portal'));
		o = s.option(form.Value, 'username', _('Username'));
		o.placeholder = _('Student or staff ID');
		o.rmempty = false;

		o = s.option(form.Value, 'password', _('Password'));
		o.password = true;
		o.rmempty = false;

		o = s.option(form.Value, 'portal', _('Portal URL'));
		o.default = DEFAULT_PORTAL;
		o.placeholder = DEFAULT_PORTAL;
		o.rmempty = false;
		o.validate = validatePortal;

		o = s.option(form.Value, 'ac_id', _('AC ID'),
			_('Portal AC ID parameter (usually 1).'));
		o.default = '1';
		o.placeholder = '1';
		o.datatype = 'uinteger';
		o.optional = true;

		o = s.option(form.Value, 'domain', _('Domain Suffix'),
			_('Optional carrier suffix appended to username (leave empty if unused).'));
		o.placeholder = '@cmcc';
		o.optional = true;

		s = wm.section(form.NamedSection, 'interfaces', 'interfaces',
			_('2. Authentication Interfaces'),
			_('Select WAN interfaces to authenticate. Network, firewall, and mwan3 configurations are never modified.'));
		o = s.option(widgets.NetworkSelect, 'interface', _('Interfaces'));
		configureNetworkSelect(o, networks);

		s = wm.section(form.NamedSection, 'keepalive', 'keepalive', _('3. Keepalive & Scheduled Re-auth'));
		addKeepaliveOptions(s);

		var resultBox = E('div', { 'style': 'margin-top:12px;' });
		var cancelBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button',
			'click': ui.hideModal
		}, _('Cancel'));

		var saveTestBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button cbi-button-positive important'
		}, _('Save & Test Login'));

		saveTestBtn.addEventListener('click', ui.createHandlerFn(self, function() {
			dom.content(resultBox, E('div', { 'class': 'alert-message notice spinning' },
				_('Validating settings…')));

			return wm.save(null, true).then(function() {
				var acct = wizardData.account || {};
				var ifaces = L.toArray(wizardData.interfaces && wizardData.interfaces['interface'])
					.map(function(v) { return String(v).trim(); })
					.filter(Boolean);
				var ka = wizardData.keepalive || {};

				if (ifaces.length === 0)
					return Promise.reject(new Error(_('Please select at least one interface.')));

				if (!uci.get('educnt', 'main'))
					uci.add('educnt', 'educnt', 'main');
				if (!uci.get('educnt', 'keepalive'))
					uci.add('educnt', 'keepalive', 'keepalive');

				uci.set('educnt', 'main', 'enabled', '1');
				uci.set('educnt', 'main', 'username', String(acct.username || '').trim());
				uci.set('educnt', 'main', 'password', String(acct.password || ''));
				uci.set('educnt', 'main', 'portal', String(acct.portal || DEFAULT_PORTAL).trim());
				uci.set('educnt', 'main', 'ac_id', String(acct.ac_id || '1').trim() || '1');
				uci.set('educnt', 'main', 'domain', String(acct.domain || '').trim());
				uci.set('educnt', 'main', 'interface', ifaces);

				uci.set('educnt', 'keepalive', 'enabled', ka.enabled === '0' ? '0' : '1');
				uci.set('educnt', 'keepalive', 'check_interval',
					(ka.check_interval != null && String(ka.check_interval).trim() !== '')
						? String(ka.check_interval).trim() : '30');
				uci.set('educnt', 'keepalive', 'retry_count',
					(ka.retry_count != null && String(ka.retry_count).trim() !== '')
						? String(ka.retry_count).trim() : '5');
				uci.set('educnt', 'keepalive', 'hotplug_check', ka.hotplug_check === '0' ? '0' : '1');
				uci.set('educnt', 'keepalive', 'reauth_enabled', ka.reauth_enabled === '0' ? '0' : '1');
				uci.set('educnt', 'keepalive', 'reauth_time',
					String(ka.reauth_time || '04:30').trim() || '04:30');

				dom.content(resultBox, E('div', { 'class': 'alert-message notice spinning' },
					_('Saving configuration and reloading service…')));

				return uci.save().then(function() {
					return commitAndApplyEducnt();
				});
			}).then(function() {
				dom.content(resultBox, E('div', { 'class': 'alert-message notice spinning' },
					_('Testing campus network authentication…')));
				return callAction('check', '');
			}).then(function(res) {
				dom.content(resultBox, self.renderWizardResults(res));
				cancelBtn.textContent = _('Close');

				uci.unload('educnt');
				return uci.load('educnt').then(function() {
					self.updateSetupBanner();
					var tasks = [ self.refreshStatus() ];
					if (self.mainMap)
						tasks.push(self.mainMap.load().then(L.bind(self.mainMap.renderContents, self.mainMap)));
					return Promise.all(tasks);
				});
			}).catch(function(err) {
				dom.content(resultBox, E('div', { 'class': 'alert-message error' },
					err && err.message ? err.message : String(err)));
			});
		}));

		return wm.render().then(function(mapNode) {
			ui.showModal(_('Campus Auth Setup Wizard'), [
				E('p', {}, _('Configure your campus network account, authentication interfaces, and keepalive schedule in one step. Network, firewall, and mwan3 settings will not be modified.')),
				mapNode,
				resultBox,
				E('div', { 'class': 'right button-row', 'style': 'margin-top:12px;' }, [
					cancelBtn,
					' ',
					saveTestBtn
				])
			], 'cbi-modal');
		});
	},

	handleSaveApply: function(ev) {
		var self = this;

		return this.handleSave(ev).then(function() {
			return commitAndApplyEducnt().then(function(applyRes) {
				if (applyRes && applyRes.ok === false) {
					ui.addNotification(null, E('p', _('Configuration saved, but service reload failed: %s').format(applyRes.error || _('Unknown error'))), 'warning');
				} else {
					ui.addNotification(null, E('p', _('Configuration saved and applied.')), 'info');
				}

				uci.unload('educnt');
				return uci.load('educnt').then(function() {
					self.updateSetupBanner();
					return self.refreshStatus();
				});
			}).catch(function(err) {
				if (err)
					ui.addNotification(null, E('p', _('Failed to apply configuration: %s').format(err.message || err)), 'error');
			});
		}, function() {
			// Save/validation error modal already shown by form.Map.save()
		});
	},

	render: function(data) {
		var status = data[1] || {};
		var networks = data[2] || [];
		var zones = data[3] || [];

		this.networks = networks;
		this.zones = zones;

		var self = this;

		this.setupBannerEl = E('div', {
			'class': 'alert-message warning',
			'style': 'display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:10px; margin-bottom:14px;'
		}, [
			E('div', {}, [
				E('strong', _('Campus Auth is not configured yet.')),
				' ',
				_('Use the Setup Wizard to enter your account, choose WAN interfaces, and enable keepalive.')
			]),
			E('button', {
				'type': 'button',
				'class': 'btn cbi-button cbi-button-positive',
				'click': ui.createHandlerFn(this, 'openWizard')
			}, _('Launch Setup Wizard'))
		]);
		this.updateSetupBanner();

		this.serviceBadgeEl = E('div', {});
		this.statusTableEl = E('table', {
			'class': 'table cbi-section-table',
			'id': 'educnt_status_table'
		}, [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, _('Interface')),
				E('th', { 'class': 'th' }, _('Device')),
				E('th', { 'class': 'th' }, _('IPv4')),
				E('th', { 'class': 'th' }, _('Status')),
				E('th', { 'class': 'th' }, _('Traffic')),
				E('th', { 'class': 'th' }, _('Online Devices')),
				E('th', { 'class': 'th right cbi-section-actions' }, _('Actions'))
			])
		]);

		this.updateStatusUI(status);

		var statusSection = E('div', { 'class': 'cbi-section' }, [
			E('div', {
				'style': 'display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:10px; margin-bottom:10px;'
			}, [
				this.serviceBadgeEl,
				E('div', { 'style': 'display:flex; flex-wrap:wrap; gap:6px;' }, [
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-neutral',
						'click': ui.createHandlerFn(this, 'refreshStatus')
					}, _('Refresh')),
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-action',
						'click': ui.createHandlerFn(this, 'handleAction', 'check', '')
					}, _('Check All')),
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-neutral',
						'click': ui.createHandlerFn(this, 'handleAction', 'reauth', '')
					}, _('Reauth All')),
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-positive',
						'click': ui.createHandlerFn(this, 'openWizard')
					}, _('Setup Wizard'))
				])
			]),
			this.statusTableEl
		]);

		var m = new form.Map('educnt');
		m.tabbed = true;
		this.mainMap = m;

		var s1 = m.section(form.NamedSection, 'main', 'educnt', _('General'));
		s1.addremove = false;
		s1.hidetitle = true;

		var o;
		var userOpt, passOpt;

		o = s1.option(form.Flag, 'enabled', _('Enable'),
			_('Enable campus network authentication service and interface event triggers.'));
		o.default = '0';
		o.rmempty = false;
		o.onchange = function(ev, section_id) {
			if (userOpt)
				userOpt.triggerValidation(section_id);
			if (passOpt)
				passOpt.triggerValidation(section_id);
		};

		userOpt = s1.option(form.Value, 'username', _('Username'),
			_('Campus network account (student or staff ID).'));
		userOpt.placeholder = _('Student or staff ID');
		userOpt.rmempty = true;
		userOpt.validate = function(section_id, value) {
			var en = this.section.formvalue(section_id, 'enabled');
			if (en === '1' && (!value || !String(value).trim()))
				return _('Username is required when authentication is enabled.');
			return true;
		};

		passOpt = s1.option(form.Value, 'password', _('Password'),
			_('Campus network account password. Stored with mode 600 permissions.'));
		passOpt.password = true;
		passOpt.rmempty = true;
		passOpt.validate = function(section_id, value) {
			var en = this.section.formvalue(section_id, 'enabled');
			if (en === '1' && (!value || String(value) === ''))
				return _('Password is required when authentication is enabled.');
			return true;
		};

		o = s1.option(widgets.NetworkSelect, 'interface', _('Interfaces'),
			_('Select WAN interfaces to authenticate. Network, firewall, and mwan3 configurations are never modified.'));
		configureNetworkSelect(o, networks);

		o = s1.option(form.Value, 'portal', _('Portal URL'),
			_('SRUN portal HTTPS address.'));
		o.default = DEFAULT_PORTAL;
		o.placeholder = DEFAULT_PORTAL;
		o.rmempty = false;
		o.validate = validatePortal;

		o = s1.option(form.Value, 'ac_id', _('AC ID'),
			_('Portal AC ID parameter (usually 1).'));
		o.default = '1';
		o.placeholder = '1';
		o.datatype = 'uinteger';
		o.rmempty = false;

		o = s1.option(form.Value, 'domain', _('Domain Suffix'),
			_('Optional carrier suffix appended to username (leave empty if unused).'));
		o.placeholder = '@cmcc';
		o.optional = true;
		o.rmempty = true;

		var s2 = m.section(form.NamedSection, 'keepalive', 'keepalive', _('Keepalive'));
		s2.addremove = !uci.get('educnt', 'keepalive');
		s2.hidetitle = true;
		addKeepaliveOptions(s2);

		this.logPreEl = E('pre', {
			'style': 'margin:10px 0 0 0; padding:10px; max-height:300px; overflow:auto; white-space:pre-wrap; word-break:break-all; font-family:monospace; font-size:12px; border:1px solid rgba(139,148,158,0.35); border-radius:4px;'
		}, _('Expand to load recent logs.'));

		var logLoaded = false;
		var logDetails = E('details', {
			'class': 'cbi-section',
			'style': 'margin-top:14px;'
		}, [
			E('summary', {
				'style': 'cursor:pointer; font-weight:600; padding:6px 0;'
			}, _('Authentication Log')),
			E('div', { 'style': 'margin-top:8px;' }, [
				E('div', { 'style': 'display:flex; gap:6px;' }, [
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-neutral',
						'click': ui.createHandlerFn(this, 'refreshLog')
					}, _('Refresh Log')),
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-negative',
						'click': ui.createHandlerFn(this, 'handleClearLog')
					}, _('Clear Log'))
				]),
				this.logPreEl
			])
		]);

		logDetails.addEventListener('toggle', function() {
			if (logDetails.open && !logLoaded) {
				logLoaded = true;
				self.refreshLog();
			}
		});

		return m.render().then(function(mapNode) {
			poll.add(function() {
				return self.refreshStatus();
			}, POLL_INTERVAL);

			if (!self.isConfigured()) {
				window.setTimeout(function() {
					self.openWizard();
				}, 0);
			}

			return E('div', {}, [
				E('h2', { 'name': 'content' }, _('Campus Auth')),
				E('div', { 'class': 'cbi-map-descr' },
					_('Campus network (SRUN) multi-WAN authentication and keepalive management.')),
				self.setupBannerEl,
				statusSection,
				mapNode,
				logDetails
			]);
		});
	}
});
