/* In-memory uci stub used only by the offline regression tests. */
let store = {}, commits = [];

function cfg_store(cfg) {
	if (type(store[cfg]) != "object")
		return null;
	return store[cfg];
}

function find_sec(cfg, sid) {
	let cs = cfg_store(cfg);
	if (cs == null || sid == null)
		return null;
	if (cs[sid] != null)
		return cs[sid];
	let m = match(sid, /^@([a-z0-9-]+)\[([0-9]+)\]$/);
	if (m == null)
		return null;
	let idx = int(m[2]), seen = 0;
	for (let k, s in cs) {
		if (s[".type"] == m[1]) {
			if (seen == idx)
				return s;
			seen++;
		}
	}
	return null;
}

export function reset() { store = {}; commits = []; }
export function get_commits() { return commits; }
/* Load a whole config: { config: { "sid": { ".type": "type", key: value } } } */
export function load(obj) {
	for (let cfg, sections in obj) {
		store[cfg] ??= {};
		for (let sid, s in sections) {
			let copy = { ".name": sid };
			for (let k, v in s)
				copy[k] = v;
			store[cfg][sid] = copy;
		}
	}
}
export function dump(cfg) {
	let out = {};
	for (let sid, s in (store[cfg] ?? {})) {
		out[sid] = {};
		for (let k, v in s)
			out[sid][k] = v;
	}
	return out;
}

export function cursor() {
	let api = {
		load: function(cfg) { return true; },
		get: function(cfg, sdk, key) {
			let s = find_sec(cfg, sdk);
			if (s == null)
				return null;
			if (key == null)
				return s[".type"] ?? null;
			return (s[key] != null) ? s[key] : null;
		},
		get_all: function(cfg, sid) {
			let s = find_sec(cfg, sid);
			return (s == null) ? null : s;
		},
		get_first: function(cfg, stype) {
			let cs = cfg_store(cfg);
			if (cs == null)
				return null;
			for (let sid, s in cs)
				if (s[".type"] == stype)
					return sid;
			return null;
		},
		set: function(cfg, sid, key, val) {
			let cs = store[cfg] ??= {};
			let s = cs[sid];
			if (s == null)
				s = cs[sid] = { ".type": "", ".name": sid };
			if (val == null) {
				/* 3-arg form: set the section type */
				s[".type"] = key;
				return true;
			}
			s[key] = val;
			return true;
		},
		delete: function(cfg, sid, key) {
			let cs = cfg_store(cfg);
			if (cs == null)
				return false;
			if (cs[sid] == null)
				return false;
			if (key == null)
				delete cs[sid];
			else
				delete cs[sid][key];
			return true;
		},
		commit: function(cfg) { push(commits, cfg); return true; },
		add: function(cfg, stype) {
			let cs = store[cfg] ??= {};
			let i = 1;
			while (cs["cfg" + i] != null)
				i++;
			let sid = "cfg" + i;
			cs[sid] = { ".type": stype, ".name": sid };
			return sid;
		},
		foreach: function(cfg, stype, fn) {
			let cs = cfg_store(cfg);
			if (cs == null)
				return;
			let names = keys(cs);
			for (let n in names) {
				let s = cs[n];
				if (stype != null && s[".type"] != stype)
					continue;
				let rv = fn(s);
				if (rv != null)
					break;
			}
		},
		save: function(cfg) { return true; },
		revert: function(cfg) { return true; },
		changes: function(cfg) { return []; }
	};
	return api;
}
