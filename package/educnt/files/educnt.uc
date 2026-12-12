#!/usr/bin/ucode
// educnt - OpenWrt 校园网（深澜 SRUN）自动登录工具
// 纯 ucode + curl 实现，基于标准 OpenWrt UCI / ubus，无 Node.js / 浏览器依赖。
//
// 用法：
//   educnt [选项] <命令> [线路]
//   educnt status           查看各线路在线状态
//   educnt login            未在线则登录（默认）
//   educnt logout           注销
//   educnt reauth           先注销再登录（推荐定时任务使用）
//   educnt check            仅在掉线时补登录
//   educnt routing          重建门户源地址分流路由
//   educnt -j status        以 JSON 格式输出结果
//   educnt -v ...           输出调试信息

'use strict';

let fs = require('fs');
let uci = require('uci');
let ubus = require('ubus');
let digest = null;
try {
	digest = require('digest');
} catch (e) {
	// OpenWrt 标准镜像通过 ucode-mod-digest 提供；精简运行时可退回 openssl
}

const LOG_PATH = '/tmp/educnt.log';
const LOG_OLD_PATH = '/tmp/educnt.log.1';
const LOG_MAX_BYTES = 131072;
const LOCK_DIR = '/var/lock';
const AUTH_LOCK_PATH = '/var/lock/educnt.lock';
const ROUTE_LOCK_PATH = '/var/lock/educnt-routing.lock';
const DEFAULT_PORTAL = 'https://xyw.hainanu.edu.cn';
const HAINANU_PORTAL_HOST = 'xyw.hainanu.edu.cn';
const HAINANU_FALLBACK_IP = '210.37.41.66';

// ---------------------------------------------------------------- 基础工具

let DEBUG = false;
let JSON_MODE = false;

function now_str() {
	let lt = localtime(time());
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d',
		lt.year, lt.mon, lt.mday, lt.hour, lt.min, lt.sec);
}

function logmsg(level, msg) {
	let line = sprintf('[%s] [%s] %s\n', now_str(), level, msg);
	let can_write = true;
	try {
		let st = fs.lstat(LOG_PATH);
		if (st) {
			if (st.type != 'file') {
				can_write = false;
			} else if (st.size > LOG_MAX_BYTES) {
				let st_old = fs.lstat(LOG_OLD_PATH);
				if (!st_old || st_old.type == 'file') {
					fs.rename(LOG_PATH, LOG_OLD_PATH);
					fs.chmod(LOG_OLD_PATH, 384);
				}
			} else {
				fs.chmod(LOG_PATH, 384);
			}
		}
	} catch (e) { }
	if (can_write) {
		try {
			let f = fs.open(LOG_PATH, 'a', 384);
			if (f) {
				f.write(line);
				f.close();
				let st = fs.lstat(LOG_PATH);
				if (st && st.type == 'file')
					fs.chmod(LOG_PATH, 384);
			}
		} catch (e) { }
	}
	warn(line);
}

function dbg(msg) {
	if (DEBUG)
		logmsg('DBG', msg);
}

function emit_json(obj) {
	printf('%J\n', obj);
}

function shellquote(s) {
	return "'" + replace('' + s, "'", "'\\''") + "'";
}

function nz(v, fallback) {
	if (v == null || v == '')
		return fallback;
	return v;
}

function acquire_lock(path) {
	try {
		fs.mkdir(LOCK_DIR, 493);
	} catch (e) { }
	let f = null;
	try {
		f = fs.open(path, 'a+e', 384);
	} catch (e) {
		f = null;
	}
	if (!f) {
		dbg('无法打开锁文件: ' + path);
		return null;
	}
	if (!f.lock('x')) {
		dbg('获取文件锁失败: ' + path);
		f.close();
		return null;
	}
	return f;
}

function release_lock(f) {
	if (!f)
		return;
	try {
		f.lock('u');
	} catch (e) { }
	try {
		f.close();
	} catch (e) { }
}

function sha1_hex(s) {
	if (digest)
		return digest.sha1(s);

	// 没有 ucode-mod-digest 时的兼容路径（需要 openssl 命令）
	let p = fs.popen("printf %s " + shellquote(s) +
		" | openssl dgst -sha1 2>/dev/null | sed 's/^.*= //'");
	let out = p ? p.read('all') : null;
	if (p)
		p.close();
	out = (out == null) ? '' : trim(out);
	if (out == '')
		logmsg('ERR', '缺少 digest 模块，且 openssl dgst -sha1 不可用');
	return out;
}

// 只允许 https，避免凭据材料走明文
function normalize_portal(raw) {
	let p = trim(nz(raw, DEFAULT_PORTAL));
	while (length(p) > 8 && substr(p, length(p) - 1, 1) == '/')
		p = substr(p, 0, length(p) - 1);
	if (substr(p, 0, 8) != 'https://' || length(p) <= 8 || substr(p, 8, 1) == '-' || match(p, /\s/))
		return null;
	return p;
}

function is_valid_ipv4(s) {
	if (s == null || !match(s, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/))
		return false;
	let parts = split(s, '.');
	for (let i = 0; i < 4; i++) {
		let n = +parts[i];
		if (n < 0 || n > 255)
			return false;
	}
	return true;
}

function json_escape(s) {
	let out = '';
	for (let i = 0; i < length(s); i++) {
		let ch = substr(s, i, 1);
		let c = ord(ch);
		if (ch == '"' || ch == '\\')
			out += '\\' + ch;
		else if (c < 0x20)
			out += sprintf('\\u%04x', c);
		else
			out += ch;
	}
	return out;
}

// ---------------------------------------------------------------- 配置与接口解析

function load_conf() {
	let dir = getenv('EDUCNT_UCI_DIR');
	let cursor = dir ? uci.cursor(dir) : uci.cursor();
	let enabled_raw = cursor.get('educnt', 'main', 'enabled');
	let username = '' + nz(cursor.get('educnt', 'main', 'username'), '');
	let password = '' + nz(cursor.get('educnt', 'main', 'password'), '');
	let ac_id = '' + nz(cursor.get('educnt', 'main', 'ac_id'), '1');
	let portal = '' + nz(cursor.get('educnt', 'main', 'portal'), DEFAULT_PORTAL);
	let domain = '' + nz(cursor.get('educnt', 'main', 'domain'), '');
	let raw_ifaces = cursor.get('educnt', 'main', 'interface');

	let ifaces = [];
	let seen = {};
	let add_iface = function(val) {
		if (val == null)
			return;
		let toks = split(trim('' + val), /\s+/);
		for (let i = 0; i < length(toks); i++) {
			let tok = toks[i];
			if (tok != '' && match(tok, /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) && !seen[tok]) {
				seen[tok] = true;
				push(ifaces, tok);
			}
		}
	};
	if (type(raw_ifaces) == 'array') {
		for (let i = 0; i < length(raw_ifaces); i++)
			add_iface(raw_ifaces[i]);
	} else if (raw_ifaces != null) {
		add_iface(raw_ifaces);
	}
	if (length(ifaces) == 0)
		ifaces = ['wan'];

	return {
		enabled: (enabled_raw == '1' || enabled_raw == 'true' || enabled_raw === true),
		configured: (username != '' && password != ''),
		username: username,
		password: password,
		ac_id: ac_id,
		portal: portal,
		domain: domain,
		interfaces: ifaces
	};
}

function iface_ip(dev) {
	if (dev == null || dev == '')
		return null;
	let p = fs.popen('ip -4 addr show dev ' + shellquote(dev) + ' 2>/dev/null');
	if (!p)
		return null;
	let out = p.read('all');
	p.close();
	if (out == null)
		return null;
	let lines = split(out, '\n');
	for (let i = 0; i < length(lines); i++) {
		let line = lines[i];
		let pos = index(line, 'inet ');
		if (pos < 0)
			continue;
		let rest = substr(line, pos + 5);
		let sp = index(rest, '/');
		if (sp < 0)
			continue;
		return substr(rest, 0, sp);
	}
	return null;
}

function resolve_targets(ifaces) {
	let conn = null;
	try {
		conn = ubus.connect();
	} catch (e) {
		conn = null;
	}
	let out = [];
	for (let i = 0; i < length(ifaces); i++) {
		let iface = ifaces[i];
		let st = null;
		if (conn) {
			try {
				st = conn.call('network.interface.' + iface, 'status');
			} catch (e) {
				st = null;
			}
		}
		let up = !!(st && st.up);
		let dev = st ? nz(st.l3_device, nz(st.device, null)) : null;
		let ip = null;
		if (st && type(st['ipv4-address']) == 'array' && length(st['ipv4-address']) > 0 && st['ipv4-address'][0])
			ip = nz(st['ipv4-address'][0].address, null);
		if (ip == null && dev != null)
			ip = iface_ip(dev);
		push(out, {
			iface: iface,
			dev: dev,
			ip: ip,
			up: up
		});
	}
	if (conn) {
		try {
			conn.disconnect();
		} catch (e) { }
	}
	return out;
}

// ---------------------------------------------------------------- 加密原语

// 字符串 -> UTF-8 字节数组
function to_bytes(s) {
	let out = [];
	let n = length(s);
	for (let i = 0; i < n; i++)
		push(out, ord(substr(s, i, 1)) & 0xff);
	return out;
}

function bytes_to_hex(b) {
	let out = '';
	for (let i = 0; i < length(b); i++)
		out += sprintf('%02x', b[i]);
	return out;
}

function concat_bytes(a, b) {
	let out = [];
	for (let i = 0; i < length(a); i++) push(out, a[i]);
	for (let i = 0; i < length(b); i++) push(out, b[i]);
	return out;
}

function u32(x) {
	return (x | 0) & 0xFFFFFFFF;
}

// MD5（输入/输出均为字节数组）
const MD5_S = [
	7,12,17,22, 7,12,17,22, 7,12,17,22, 7,12,17,22,
	5, 9,14,20, 5, 9,14,20, 5, 9,14,20, 5, 9,14,20,
	4,11,16,23, 4,11,16,23, 4,11,16,23, 4,11,16,23,
	6,10,15,21, 6,10,15,21, 6,10,15,21, 6,10,15,21
];

const MD5_K = [
	0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
	0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
	0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
	0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
	0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
	0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
	0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
	0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391
];

function md5_raw(bytes) {
	let n = length(bytes);
	let msg = [];
	for (let i = 0; i < n; i++) msg[i] = bytes[i] & 0xff;
	let ml = n;
	msg[ml] = 0x80;
	ml++;
	while ((ml % 64) != 56) { msg[ml] = 0; ml++; }
	let bits = n * 8;
	let lo = u32(bits);
	let hi = int(bits / 4294967296);
	for (let i = 0; i < 4; i++) msg[ml + i] = (lo >> (8 * i)) & 0xff;
	for (let i = 0; i < 4; i++) msg[ml + 4 + i] = (hi >> (8 * i)) & 0xff;
	ml += 8;

	let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;

	for (let chunk = 0; chunk < ml; chunk += 64) {
		let M = [];
		for (let j = 0; j < 16; j++) {
			let o = chunk + j * 4;
			M[j] = u32(msg[o] | (msg[o + 1] << 8) | (msg[o + 2] << 16) | (msg[o + 3] << 24));
		}
		let A = a0, B = b0, C = c0, D = d0;
		for (let i = 0; i < 64; i++) {
			let F, g;
			if (i < 16) {
				F = (B & C) | ((~B) & D);
				g = i;
			} else if (i < 32) {
				F = (D & B) | ((~D) & C);
				g = (5 * i + 1) % 16;
			} else if (i < 48) {
				F = B ^ C ^ D;
				g = (3 * i + 5) % 16;
			} else {
				F = C ^ (B | (~D));
				g = (7 * i) % 16;
			}
			F = u32(F + A + MD5_K[i] + M[g]);
			let sh = MD5_S[i];
			let rot = u32((F << sh) | (F >> (32 - sh)));
			A = D; D = C; C = B;
			B = u32(B + rot);
		}
		a0 = u32(a0 + A);
		b0 = u32(b0 + B);
		c0 = u32(c0 + C);
		d0 = u32(d0 + D);
	}

	let vals = [a0, b0, c0, d0];
	let out = [];
	for (let i = 0; i < 4; i++) {
		let v = vals[i];
		push(out, v & 0xff);
		push(out, (v >> 8) & 0xff);
		push(out, (v >> 16) & 0xff);
		push(out, (v >> 24) & 0xff);
	}
	return out;
}

function md5_hex(str) {
	return bytes_to_hex(md5_raw(to_bytes(str)));
}

// HMAC-MD5（站点前端 md5(password, token) = HMAC(key=token, msg=password)）
function hmac_md5_raw(key_bytes, msg_bytes) {
	let key = key_bytes;
	if (length(key) > 64)
		key = md5_raw(key);
	let kb = [];
	for (let i = 0; i < 64; i++)
		kb[i] = i < length(key) ? key[i] : 0;
	let ipad = [], opad = [];
	for (let i = 0; i < 64; i++) {
		ipad[i] = kb[i] ^ 0x36;
		opad[i] = kb[i] ^ 0x5c;
	}
	let inner = md5_raw(concat_bytes(ipad, msg_bytes));
	return md5_raw(concat_bytes(opad, inner));
}

function hmac_md5_hex(key_str, msg_str) {
	return bytes_to_hex(hmac_md5_raw(to_bytes(key_str), to_bytes(msg_str)));
}

// XXTEA（对应 Portal.js 的 encode(str, key)）
function xxtea_encrypt_bytes(data, key_str) {
	let v = [];
	let c = length(data);
	for (let i = 0; i < c; i += 4) {
		let w = data[i];
		if (i + 1 < c) w |= (data[i + 1] << 8);
		if (i + 2 < c) w |= (data[i + 2] << 16);
		if (i + 3 < c) w |= (data[i + 3] << 24);
		v[i >> 2] = u32(w);
	}
	v[length(v)] = c;

	let key_bytes = to_bytes(key_str);
	let key_words = int((length(key_bytes) + 3) / 4);
	if (key_words < 4)
		key_words = 4;
	let kk = [];
	for (let i = 0; i < key_words; i++) {
		let w = 0;
		let base = i * 4;
		for (let j = 0; j < 4; j++) {
			let b = (base + j < length(key_bytes)) ? key_bytes[base + j] : 0;
			w |= b << (8 * j);
		}
		kk[i] = u32(w);
	}

	let n = length(v) - 1;
	let z = v[n];
	let y = v[0];
	let delta = 0x9E3779B9;
	let rounds = 6 + int(52 / (n + 1));
	let sum = 0;
	let p = 0;

	for (let q = 0; q < rounds; q++) {
		sum = u32(sum + delta);
		let e = (sum >> 2) & 3;
		for (p = 0; p < n; p++) {
			y = v[p + 1];
			let m = u32((z >> 5) ^ u32(y << 2));
			m = u32(m + u32((y >> 3) ^ u32(z << 4) ^ (sum ^ y)));
			m = u32(m + u32(kk[(p & 3) ^ e] ^ z));
			z = v[p] = u32(v[p] + m);
		}
		y = v[0];
		let m2 = u32((z >> 5) ^ u32(y << 2));
		m2 = u32(m2 + u32((y >> 3) ^ u32(z << 4) ^ (sum ^ y)));
		m2 = u32(m2 + u32(kk[(p & 3) ^ e] ^ z));
		z = v[n] = u32(v[n] + m2);
	}

	let out = [];
	for (let i = 0; i <= n; i++) {
		push(out, v[i] & 0xff);
		push(out, (v[i] >> 8) & 0xff);
		push(out, (v[i] >> 16) & 0xff);
		push(out, (v[i] >> 24) & 0xff);
	}
	return out;
}

const B64_ALPHA = 'LVoJPiCN2R8G90yg+hmFHuacZ1OWMnrsSTXkYpUq/3dlbfKwv6xztjI7DeBE45QA';

function b64_custom(bytes) {
	let out = '';
	let n = length(bytes);
	for (let i = 0; i < n; i += 3) {
		let b0 = bytes[i];
		let b1 = 0;
		let b2 = 0;
		if (i + 1 < n) b1 = bytes[i + 1];
		if (i + 2 < n) b2 = bytes[i + 2];
		let v = (b0 << 16) | (b1 << 8) | b2;
		out += substr(B64_ALPHA, (v >> 18) & 63, 1);
		out += substr(B64_ALPHA, (v >> 12) & 63, 1);
		if (i + 1 < n)
			out += substr(B64_ALPHA, (v >> 6) & 63, 1);
		else
			out += '=';
		if (i + 2 < n)
			out += substr(B64_ALPHA, v & 63, 1);
		else
			out += '=';
	}
	return out;
}

// ---------------------------------------------------------------- 网络与路由

function http_get(dev, url, params) {
	let curl_cmd = sprintf("curl -4 -sS --proto '=https' --connect-timeout 5 --max-time %d --interface %s -G %s",
		12, shellquote(dev), shellquote(url));
	if (params) {
		let ks = keys(params);
		for (let i = 0; i < length(ks); i++) {
			let k = ks[i];
			curl_cmd += ' --data-urlencode ' + shellquote(k + '=' + params[k]);
		}
	}
	let cmd = 'exec 3>&1; err=$(' + curl_cmd + ' 2>&1 1>&3); rc=$?; ' +
		'[ "$rc" -ne 0 ] && printf "__EDUCNT_ERR__:%s" "$err" >&3; exit "$rc"';
	dbg(sprintf('HTTP %s %s', dev, url));
	for (let attempt = 0; attempt < 3; attempt++) {
		let p = fs.popen(cmd);
		let out = p ? p.read('all') : null;
		let rc = p ? p.close() : -1;
		if (rc == 0 && out != null && out != '')
			return out;
		let detail = '';
		if (rc != 0 && out != null && out != '') {
			let pos = index(out, '__EDUCNT_ERR__:');
			if (pos >= 0)
				detail = trim(substr(out, pos + 15));
			detail = replace(detail, /[\r\n]+/g, ' ');
			detail = replace(detail, /\?[^\s'"]*/g, '?<redacted>');
			if (length(detail) > 200)
				detail = substr(detail, 0, 200) + '...';
		}
		if (attempt < 2) {
			dbg(sprintf('HTTP 第 %d 次失败 (rc=%s%s)，重试',
				attempt + 1, rc, detail != '' ? ', ' + detail : ''));
			sleep(2000);
		} else {
			dbg(sprintf('HTTP 第 %d 次失败 (rc=%s%s)',
				attempt + 1, rc, detail != '' ? ', ' + detail : ''));
		}
	}
	return null;
}

function unwrap_jsonp(s) {
	if (s == null)
		return null;
	let i = index(s, '(');
	let j = rindex(s, ')');
	if (i < 0 || j <= i)
		return null;
	let body = substr(s, i + 1, j - i - 1);
	try {
		return json(body);
	} catch (e) {
		dbg('JSON parse failed');
		return null;
	}
}

function resolve_portal_ips(portal) {
	let host = replace(portal, /^https?:\/\//, '');
	let slash = index(host, '/');
	if (slash >= 0) host = substr(host, 0, slash);
	let colon = index(host, ':');
	if (colon >= 0) host = substr(host, 0, colon);
	host = trim(host);

	if (is_valid_ipv4(host))
		return [host];

	let ips = [];
	let seen = {};
	let p = fs.popen('nslookup ' + shellquote(host) + ' 2>/dev/null');
	let out = p ? p.read('all') : null;
	if (p)
		p.close();
	if (out != null) {
		let seen_name = false;
		let lines = split(out, '\n');
		for (let i = 0; i < length(lines); i++) {
			let l = trim(lines[i]);
			if (substr(l, 0, 5) == 'Name:') {
				seen_name = true;
			} else if (seen_name && match(l, /^Address(\s+[0-9]+)?:/)) {
				let rest = trim(substr(l, index(l, ':') + 1));
				let tok = split(rest, /\s+/)[0];
				if (is_valid_ipv4(tok) && !seen[tok]) {
					seen[tok] = true;
					push(ips, tok);
				}
			}
		}
	}
	if (length(ips) == 0 && lc(host) == HAINANU_PORTAL_HOST)
		push(ips, HAINANU_FALLBACK_IP);
	return ips;
}

function discover_mwan3_tables() {
	let default_tbl = {};
	let any_tbl = {};
	for (let t = 1; t <= 16; t++) {
		let p = fs.popen(sprintf('ip -4 route show table %d 2>/dev/null', t));
		if (!p)
			continue;
		let out = p.read('all');
		p.close();
		if (out == null || out == '')
			continue;
		let lines = split(out, '\n');
		for (let i = 0; i < length(lines); i++) {
			let line = trim(lines[i]);
			if (line == '')
				continue;
			let toks = split(line, /\s+/);
			for (let j = 0; j + 1 < length(toks); j++) {
				if (toks[j] == 'dev') {
					let d = toks[j + 1];
					if (toks[0] == 'default' && default_tbl[d] == null)
						default_tbl[d] = t;
					if (any_tbl[d] == null)
						any_tbl[d] = t;
					break;
				}
			}
		}
	}
	return { default_tbl: default_tbl, any_tbl: any_tbl };
}

function read_managed_rules(min_pref, max_pref) {
	let rules = {};
	let p = fs.popen('ip -4 rule show 2>/dev/null');
	if (!p)
		return rules;
	let out = p.read('all');
	p.close();
	if (out == null)
		return rules;
	let lines = split(out, '\n');
	for (let i = 0; i < length(lines); i++) {
		let m = match(trim(lines[i]), /^([0-9]+):\s+(.*)$/);
		if (!m)
			continue;
		let pref = +m[1];
		if (pref < min_pref || pref >= max_pref)
			continue;
		if (!rules[pref])
			rules[pref] = [];
		let rm = match(m[2], /^from\s+(\S+)\s+lookup\s+(\S+)$/);
		push(rules[pref], rm ? { from: rm[1], tbl: rm[2] } : { from: null, tbl: null });
	}
	return rules;
}

// 确保本机发往门户的包按绑定的源地址走对应 WAN 表，避免被 mwan3 改写到已在线的其他 WAN
function ensure_routing(targets, portal) {
	let lock = acquire_lock(ROUTE_LOCK_PATH);

	let portal_ips = resolve_portal_ips(portal);
	for (let i = 0; i < length(portal_ips); i++) {
		let h = fs.popen('ipset add mwan3_custom_ipv4 ' + shellquote(portal_ips[i]) + ' -exist 2>/dev/null');
		if (h) {
			h.read('all');
			h.close();
		}
	}

	let tables = discover_mwan3_tables();
	let slot_count = (length(targets) > 16) ? length(targets) : 16;
	let min_pref = 510;
	let max_pref = min_pref + slot_count;
	let existing = read_managed_rules(min_pref, max_pref);

	let desired = {};
	for (let i = 0; i < length(targets); i++) {
		let t = targets[i];
		let pref = min_pref + i;
		if (t.dev == null || t.ip == null)
			continue;
		let tbl = (tables.default_tbl[t.dev] != null) ? tables.default_tbl[t.dev] : tables.any_tbl[t.dev];
		if (tbl == null)
			continue;
		desired[pref] = { ip: t.ip, tbl: '' + tbl };
	}

	for (let pref = min_pref; pref < max_pref; pref++) {
		let cur = existing[pref];
		let want = desired[pref];
		if (want != null) {
			if (cur != null && length(cur) == 1 && cur[0].from == want.ip && cur[0].tbl == want.tbl)
				continue;
			let del_n = cur ? length(cur) : 0;
			for (let k = 0; k < del_n; k++) {
				let hd = fs.popen(sprintf('ip -4 rule del pref %d 2>/dev/null', pref));
				if (hd) { hd.read('all'); hd.close(); }
			}
			let ha = fs.popen(sprintf('ip -4 rule add from %s lookup %s pref %d 2>/dev/null',
				shellquote(want.ip), shellquote(want.tbl), pref));
			if (ha) { ha.read('all'); ha.close(); }
		} else if (cur != null && length(cur) > 0) {
			for (let k = 0; k < length(cur); k++) {
				let hd = fs.popen(sprintf('ip -4 rule del pref %d 2>/dev/null', pref));
				if (hd) { hd.read('all'); hd.close(); }
			}
		}
	}

	release_lock(lock);
}

// ---------------------------------------------------------------- 认证流程

function get_challenge(dev, ip, username, portal) {
	let raw = http_get(dev, portal + '/cgi-bin/get_challenge', {
		callback: 'cb',
		username: username,
		ip: ip
	});
	let r = unwrap_jsonp(raw);
	if (r == null)
		return null;
	if (r.error && r.error != 'ok')
		return null;
	let ch = r.challenge;
	// challenge 必须是 16~128 位的非空字符串，避免门户异常时退化成空密钥
	if (ch == null || length(ch) < 16 || length(ch) > 128)
		return null;
	dbg(sprintf('%s challenge 长度 %d', dev, length(ch)));
	return ch;
}

function action_result(target, success, message) {
	return {
		iface: target.iface,
		dev: target.dev || '',
		ip: target.ip || '',
		success: success,
		message: message
	};
}

function do_login(conf, portal, target) {
	let dev = target.dev;
	let iface = target.iface;
	if (dev == null) {
		logmsg('ERR', sprintf('%s 未找到对应设备，跳过', iface));
		return action_result(target, false, 'no_device');
	}
	let ip = target.ip;
	if (ip == null) {
		logmsg('ERR', sprintf('%s(%s) 没有 IPv4 地址，跳过', iface, dev));
		return action_result(target, false, 'no_ipv4');
	}
	let username = conf.username + nz(conf.domain, '');
	let password = conf.password;
	let acid = nz(conf.ac_id, '1');

	let challenge = get_challenge(dev, ip, username, portal);
	if (challenge == null) {
		logmsg('ERR', sprintf('%s 获取 challenge 失败（网络不通或被拦截）', iface));
		return action_result(target, false, 'get_challenge_failed');
	}

	let hmd5 = hmac_md5_hex(challenge, password);
	// 与浏览器 JSON.stringify 完全一致的紧凑 JSON（注意 acid 在 Portal.js 里是字符串，例如 "1"）
	let info_json = '{"username":"' + json_escape(username) + '","password":"' +
		json_escape(password) + '","ip":"' + json_escape(ip) + '","acid":"' +
		json_escape('' + acid) + '","enc_ver":"srun_bx1"}';
	let info = '{SRBX1}' + b64_custom(xxtea_encrypt_bytes(to_bytes(info_json), challenge));

	let n = '200', type = '1';
	let chk = challenge + username + challenge + hmd5 + challenge + acid +
		challenge + ip + challenge + n + challenge + type + challenge + info;
	let chksum = sha1_hex(chk);

	let resp = unwrap_jsonp(http_get(dev, portal + '/cgi-bin/srun_portal', {
		callback: 'cb',
		action: 'login',
		username: username,
		password: '{MD5}' + hmd5,
		os: 'Linux',
		name: 'Linux',
		double_stack: '0',
		chksum: chksum,
		info: info,
		ac_id: acid,
		ip: ip,
		n: n,
		type: type
	}));

	if (resp == null) {
		logmsg('ERR', sprintf('%s 登录请求无响应', iface));
		return action_result(target, false, 'request_failed');
	}
	let code = '';
	if (resp.error)
		code = resp.error;
	else if (resp.ecode)
		code = resp.ecode;
	let suc = '';
	if (resp.suc_msg)
		suc = resp.suc_msg;
	if (code == 'ok' || suc == 'login_ok') {
		logmsg('OK', sprintf('%s (%s) 登录成功', iface, ip));
		return action_result(target, true, 'login_ok');
	}
	if (code == 'ip_already_online_error' || resp.error_msg == 'ip_already_online_error' ||
	    resp.ecode == 'E2620' || index(nz(resp.error_msg, ''), 'already online') >= 0) {
		logmsg('OK', sprintf('%s (%s) 已在线', iface, ip));
		return action_result(target, true, 'already_online');
	}
	let err_detail = '' + nz(resp.error_msg, nz(code, nz(resp.ecode, 'login_failed')));
	logmsg('ERR', sprintf('%s 登录失败: error=%s ecode=%s msg=%s',
		iface, code, nz(resp.ecode, ''), nz(resp.error_msg, '')));
	return action_result(target, false, err_detail);
}

function do_logout(conf, portal, target) {
	let dev = target.dev;
	let iface = target.iface;
	if (dev == null) {
		logmsg('ERR', sprintf('%s 未找到对应设备，跳过', iface));
		return action_result(target, false, 'no_device');
	}
	let ip = target.ip;
	if (ip == null) {
		logmsg('ERR', sprintf('%s(%s) 没有 IPv4 地址，跳过', iface, dev));
		return action_result(target, false, 'no_ipv4');
	}
	let username = conf.username + nz(conf.domain, '');
	let acid = nz(conf.ac_id, '1');

	let resp = unwrap_jsonp(http_get(dev, portal + '/cgi-bin/srun_portal', {
		callback: 'cb',
		action: 'logout',
		username: username,
		ip: ip,
		ac_id: acid
	}));
	if (resp == null) {
		logmsg('ERR', sprintf('%s 注销请求无响应', iface));
		return action_result(target, false, 'request_failed');
	}
	if (resp.error == 'ok' || resp.suc_msg == 'logout_ok') {
		logmsg('OK', sprintf('%s (%s) 注销成功', iface, ip));
		return action_result(target, true, 'logout_ok');
	}
	let msg = '' + nz(resp.error, nz(resp.ecode, 'logout_failed'));
	logmsg('WARN', sprintf('%s 注销返回: %s', iface, msg));
	return action_result(target, false, msg);
}

function status_log(level, msg) {
	if (JSON_MODE)
		dbg(msg);
	else
		logmsg(level, msg);
}

function do_status(portal, target) {
	let dev = target.dev;
	let iface = target.iface;
	let item = {
		iface: iface,
		dev: dev || '',
		ip: target.ip || '',
		up: target.up,
		online: false,
		bytes: null,
		online_devices: null,
		error: ''
	};
	if (dev == null) {
		status_log('WARN', sprintf('%s 未找到对应设备', iface));
		item.error = 'no_device';
		return item;
	}
	if (target.ip == null) {
		status_log('WARN', sprintf('%s(%s) 无 IPv4 地址', iface, dev));
		item.error = 'no_ipv4';
		return item;
	}
	let r = unwrap_jsonp(http_get(dev, portal + '/cgi-bin/rad_user_info', { callback: 'cb' }));
	if (r == null) {
		status_log('WARN', sprintf('%s (%s) 查询失败/未认证', iface, target.ip));
		item.error = 'query_failed';
		return item;
	}
	if (r.error == 'ok') {
		let bytes = (r.all_bytes != null) ? r.all_bytes : ((r.sum_bytes != null) ? r.sum_bytes : null);
		let devices = (r.online_device_total != null) ? r.online_device_total : null;
		status_log('INFO', sprintf('%s (%s) 在线  流量=%s  在线设备=%s',
			iface, target.ip, bytes != null ? bytes : '?', devices != null ? devices : '?'));
		item.online = true;
		item.bytes = bytes;
		item.online_devices = devices;
		return item;
	}
	let err = '' + nz(r.error, 'offline');
	status_log('WARN', sprintf('%s (%s) 未在线 (%s)', iface, target.ip, err));
	item.error = err;
	return item;
}

function is_online(portal, target) {
	if (target.dev == null || target.ip == null)
		return false;
	let r = unwrap_jsonp(http_get(target.dev, portal + '/cgi-bin/rad_user_info', { callback: 'cb' }));
	if (r != null && r.error == 'ok')
		return true;
	dbg(sprintf('%s (%s) 未在线', target.iface, target.ip));
	return false;
}

function verify_online(portal, target, tries) {
	for (let i = 0; i < tries; i++) {
		sleep(2000);
		if (is_online(portal, target))
			return true;
		dbg(sprintf('%s 第 %d 次在线确认未通过', target.iface, i + 1));
	}
	return false;
}

function wait_offline(portal, target, tries) {
	for (let i = 0; i < tries; i++) {
		sleep(2000);
		if (!is_online(portal, target))
			return true;
	}
	return false;
}

function do_reauth(conf, portal, target) {
	if (target.dev == null) {
		logmsg('ERR', sprintf('%s 未找到对应设备，跳过', target.iface));
		return action_result(target, false, 'no_device');
	}
	if (target.ip == null) {
		logmsg('ERR', sprintf('%s(%s) 没有 IPv4 地址，跳过', target.iface, target.dev));
		return action_result(target, false, 'no_ipv4');
	}
	do_logout(conf, portal, target);
	wait_offline(portal, target, 4);
	let last_msg = 'reauth_failed';
	for (let attempt = 0; attempt < 2; attempt++) {
		let res = do_login(conf, portal, target);
		if (res.success && verify_online(portal, target, 5)) {
			logmsg('OK', sprintf('%s 重认证完成并确认在线', target.iface));
			return action_result(target, true, 'reauth_ok');
		}
		last_msg = res.success ? 'verify_online_failed' : res.message;
		if (attempt == 0)
			sleep(2000);
	}
	logmsg('ERR', sprintf('%s 重认证后仍未确认在线', target.iface));
	return action_result(target, false, last_msg);
}

// ---------------------------------------------------------------- 主程序

const HELP_TEXT = join('\n', [
	'educnt - 海南大学校园网自动登录 (OpenWrt)',
	'',
	'用法:',
	'  educnt [选项] <命令> [线路]',
	'',
	'命令:',
	'  login  [线路]   登录；不带线路时依次登录全部线路（默认）',
	'  logout [线路]   注销；不带线路时依次注销全部线路',
	'  reauth [线路]   重新认证：逐条 注销 → 登录 → 确认在线 后才处理下一条',
	'  check  [线路]   仅在掉线时补登录',
	'  status [线路]   查看在线状态（无需账号密码）',
	'  routing         仅重建门户分流路由（hotplug 调用，无需账号密码）',
	'',
	'选项:',
	'  -h, --help      显示本帮助',
	'  -v, --verbose   输出调试日志',
	'  -j, --json      以 JSON 格式输出结果到标准输出',
	'',
	'线路:',
	'  OpenWrt 逻辑接口名（对应 UCI educnt.main.interface，如 wan / wan1 / wan2）',
	'',
	'示例:',
	'  educnt                 登录全部配置线路',
	'  educnt reauth          逐条重认证全部线路',
	'  educnt reauth wan1     只重认证 wan1',
	'  educnt check           掉线才登录',
	'  educnt --json status   以 JSON 查看状态',
	'',
	'配置: /etc/config/educnt    日志: ' + LOG_PATH
]);

function fail_early(action, conf, portal, code, msg) {
	logmsg('ERR', msg);
	if (JSON_MODE) {
		if (action == 'status') {
			emit_json({
				configured: conf ? conf.configured : false,
				enabled: conf ? conf.enabled : false,
				portal: portal || (conf ? conf.portal : DEFAULT_PORTAL),
				items: [],
				error: code
			});
		} else if (action == 'routing') {
			emit_json({ action: 'routing', ok: false, error: code });
		} else {
			emit_json({ action: action, ok: 0, fail: 1, items: [], error: code });
		}
	}
	exit(2);
}

function main() {
	let argv = [];
	let want_help = false;
	for (let i = 0; i < length(ARGV); i++) {
		let a = ARGV[i];
		if (a == '-h' || a == '--help' || a == 'help') {
			want_help = true;
		} else if (a == '-v' || a == '--verbose') {
			DEBUG = true;
		} else if (a == '-j' || a == '--json') {
			JSON_MODE = true;
		} else if (substr(a, 0, 1) == '-') {
			warn(sprintf('未知选项: %s\n', a));
			if (JSON_MODE)
				emit_json({ action: 'error', ok: 0, fail: 1, items: [], error: 'unknown_option' });
			else
				print(HELP_TEXT, '\n');
			exit(2);
		} else {
			push(argv, a);
		}
	}

	if (want_help) {
		print(HELP_TEXT, '\n');
		exit(0);
	}

	let action = 'login';
	if (length(argv) > 0)
		action = argv[0];
	let only = null;
	if (length(argv) > 1)
		only = argv[1];

	let known = ['status', 'login', 'logout', 'reauth', 'check', 'routing'];
	let valid = false;
	for (let i = 0; i < length(known); i++) {
		if (known[i] == action)
			valid = true;
	}
	if (!valid) {
		warn(sprintf('未知操作: %s\n', action));
		if (JSON_MODE)
			emit_json({ action: action, ok: 0, fail: 1, items: [], error: 'unknown_action' });
		else
			print(HELP_TEXT, '\n');
		exit(2);
	}

	let conf = load_conf();
	let portal = normalize_portal(conf.portal);
	if (portal == null)
		fail_early(action, conf, conf.portal, 'invalid_portal', 'portal 必须是以 https:// 开头的合法地址');

	let need_cred = (action != 'status' && action != 'routing');
	if (need_cred && !conf.configured)
		fail_early(action, conf, portal, 'missing_credentials', '配置缺少 username / password，请通过 LuCI 或 educnt-setup 配置');

	let mutating = (action == 'login' || action == 'logout' || action == 'reauth' || action == 'check');
	let auth_lock = mutating ? acquire_lock(AUTH_LOCK_PATH) : null;

	let all = resolve_targets(conf.interfaces);
	ensure_routing(all, portal);
	if (action == 'routing') {
		logmsg('INFO', '门户路由规则已重建');
		if (JSON_MODE)
			emit_json({ action: 'routing', ok: true });
		exit(0);
	}

	let targets = [];
	for (let i = 0; i < length(all); i++) {
		if (only == null || all[i].iface == only)
			push(targets, all[i]);
	}
	if (length(targets) == 0) {
		release_lock(auth_lock);
		fail_early(action, conf, portal, 'unknown_interface', '没有匹配的线路: ' + nz(only, '(空)'));
	}

	let items = [];
	let ok = 0, fail = 0;
	for (let i = 0; i < length(targets); i++) {
		let t = targets[i];
		let did_mutate = false;
		if (action == 'status') {
			let res = do_status(portal, t);
			push(items, res);
			if (res.online) ok++; else fail++;
		} else {
			let res = null;
			if (action == 'logout') {
				res = do_logout(conf, portal, t);
				did_mutate = true;
			} else if (action == 'reauth') {
				res = do_reauth(conf, portal, t);
				did_mutate = true;
			} else if (action == 'login') {
				res = do_login(conf, portal, t);
				did_mutate = true;
			} else if (action == 'check') {
				if (t.dev == null) {
					logmsg('ERR', sprintf('%s 未找到对应设备，跳过', t.iface));
					res = action_result(t, false, 'no_device');
				} else if (t.ip == null) {
					logmsg('ERR', sprintf('%s(%s) 没有 IPv4 地址，跳过', t.iface, t.dev));
					res = action_result(t, false, 'no_ipv4');
				} else if (is_online(portal, t)) {
					res = action_result(t, true, 'already_online');
				} else {
					res = do_login(conf, portal, t);
					did_mutate = true;
				}
			}
			push(items, res);
			if (res && res.success) ok++; else fail++;
		}
		if (did_mutate && i + 1 < length(targets))
			sleep(2000);
	}

	release_lock(auth_lock);

	if (action != 'status')
		logmsg('INFO', sprintf('完成: 成功 %d，失败 %d', ok, fail));

	if (JSON_MODE) {
		if (action == 'status') {
			emit_json({
				configured: conf.configured,
				enabled: conf.enabled,
				portal: portal,
				items: items
			});
		} else {
			emit_json({
				action: action,
				ok: ok,
				fail: fail,
				items: items
			});
		}
	}

	exit(fail > 0 ? 1 : 0);
}

main();
