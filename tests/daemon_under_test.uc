// SPDX-License-Identifier: GPL-2.0-or-later
// wifiroamd - multi-AP topology & 802.11k/v/r roaming orchestration daemon
// Roles: cap (controller AP) / sap (satellite AP) / unconfigured
//
// ucode notes:
//  - for (v in array) iterates VALUES; for (k, v in obj) iterates key+value
//  - libubus.open_channel(sock, rx_cb, disconnect_cb); rx_cb(req) single arg
//  - channel.request({method, data, return:"ignore"}) fire & forget
//  - channel.defer({method, data, data_cb, cb}) request/response
'use strict';

import * as libubus from "ubus";
import * as uloop from "uloop";
import * as socket from "socket";
import * as fs from "fs";
import * as uci from "uci";
import { sha256 } from "digest";

// ---- test harness: controllable clock ----
let __fake_now = 1700000000;
let time = function() { return __fake_now; };


// ---------------------------------------------------------------- constants
const UDP_PORT = 50607;
const TCP_PORT = 50608;
const MAGIC = "WIFIROAM1";
const ALIAS_DIR = "/etc/wifiroam";
const ALIAS_PATH = ALIAS_DIR + "/aliases.json";
// 已被主路由删除的子AP：持久化拒绝其重新认证，确保删除动作不会因
// 子AP 当时离线而失效（重新配对时清除）
const REVOKED_PATH = ALIAS_DIR + "/revoked.json";
const PEER_TTL = 30;        // s without hello -> offline
const DISCOVER_TTL = 1800;  // s unconfigured device stays in discover list
// 发现列表保留 30 分钟：子路由在配对/重启过程中会短暂停止广播，太短会让
// 它从「发现新设备」里消失，用户以为失败又去重新添加。
const HELLO_INTERVAL = 5000;
const TICK_INTERVAL = 10000;
const MAX_EVENTS = 100;
const WIRED_TTL = 300;    // s wired client stays listed after last FDB sighting
const STEER_COOLDOWN = 15;  // s 同一终端两次 BSS Transition 引导的最小间隔
const MIN_STEER_ASSOC = 10; // s 终端入网后至少稳定这么久才允许被引导
// 信号检测节奏：2s 一次采样，连续 2 次低于阈值才引导（约 4s 响应），
// 既比原来的 10s 检测快得多，又不会被瞬时抖动误触发。
const STEER_TICK_MS = 2000;
const STEER_LOW_SAMPLES = 2;
const BACKHAUL_SECTION = "wifiroam_bh";
const BACKHAUL_DEFAULT_SSID = "wifiroam-bh";
const BACKHAUL_CAPS_PATH = ALIAS_DIR + "/caps.json";
const BACKHAUL_MODES = [ "auto", "mesh", "wds" ];
// 能力探测逻辑版本：升级探测规则后旧 caps.json 必须失效重算
const CAPS_VER = 7;
// 配对时改中继 AP 模式前的接口备份，退出组网时据此恢复
const RELAY_BACKUP_PATH = ALIAS_DIR + "/relay_backup.json";

// 终端历史、固定 AP、定时断网
const DEVICES_PATH = ALIAS_DIR + "/devices.json";
const DEVICES_MAX = 512;
const DEVICES_FLUSH = 60;
const STEER_KICK_AFTER = 3;        // 连续 BTM 引导无果后强制断开
const STEER_KICK_COOLDOWN = 300;   // s 同一终端两次强制断开的最小间隔
const PIN_BAN_MS = 120000;         // 固定终端连错 AP 时 hostapd 禁入时长
const PIN_KICK_COOLDOWN = 30;      // s 同一终端两次踢回目标 AP 的最小间隔
const BAN_TABLE = "wifiroam_ban";
const BAN_NFT_FILE = "/tmp/wifiroam-ban.nft";
const BAN_DEFAULT_ON = "22:00";
const BAN_DEFAULT_OFF = "07:00";
// 控制通道：同时存在的未认证连接上限，以及未认证连接的回收时间
const MAX_UNAUTH_CONNS = 16;
const AUTH_TIMEOUT_MS = 30000;
// 在线终端的「最近在线」时间落盘间隔：没有状态变化时不写闪存
const DEVICES_IDLE_FLUSH = 600;

// 访客网络：每台 AP 各自建一个独立子网 + DHCP + 防火墙隔离区，
// 访客口统一挂到 br-guest（接口名 netifd 限制为 15 字符以内）。
const GUEST_SECTION = "guest";
const GUEST_IFACE = "wifiroam_guest";
const GUEST_DEV = "wifiroam_guest_dev";
const GUEST_BRIDGE = "br-guest";
const GUEST_ZONE = "wifiroam_guest_zone";
const GUEST_FWD_WAN = "wifiroam_guest_fwd_wan";
const GUEST_FWD_LAN = "wifiroam_guest_fwd_lan";
const GUEST_SNAT = "wifiroam_guest_snat";
const GUEST_IP = "172.16.10.1";
const GUEST_NET = "172.16.10.0/24";
const GUEST_DEFAULT_SSID = "Guest";
const GUEST_SEC_PREFIX = "wifiroam_guest_";
const GUEST_NFT_TABLE = "wifiroam_guest";
// 协议/行为版本：LuCI 侧要求一致，不一致时「重启」会自动 stop+start 修复
const DAEMON_VERSION = 27;

const ROAM_KEYS = [
	"ieee80211r", "mobility_domain", "ft_over_ds", "ft_psk_generate_local",
	"nas_identifier", "pmk_r1_push", "r0kh", "r1kh", "reassociation_deadline",
	"ieee80211k", "rrm_neighbor_report", "rrm_beacon_report",
	"ieee80211v", "bss_transition",
];

// ------------------------------------------------------------------ globals
let daemon_started = time();  // 进程启动时刻，用于识别「重启后仍是旧进程」
let ubusc;              // ubus connection
let udp_sock;           // discovery socket
let tcp_srv;            // sync listen socket
let conn_seq = 0;       // TCP 控制通道连接序号

// 前向声明：ucode 单遍编译不提升函数声明，使用点必须晚于绑定点
let sap_report, push_aliases_to, push_roam_to, push_backhaul_to, push_offload_to, push_wifi_to, push_guest_to, apply_result_update, apply_backhaul_result_update, apply_wifi_result_update, apply_offload_result_update, apply_guest_result_update, ensure_token, reconfigure, conn_close, leave_all_peers, apply_role_change, sap_leave_network, relay_mode_apply, relay_mode_restore, sap_relay_ensure, roam_default_init, backhaul_selfcheck, backhaul_ifname, backhaul_sta_bridge, backhaul_after_apply, backhaul_sta_reauth, bh_wired_port, bh_ifname_cached;
// 访客网络：前向声明后置赋值函数（ucode 不提升函数声明）
let guest_port_sync, guest_after_reload, apply_guest_local, guest_save_local, guest_tick;
let state = {
	cfg: {},            // uci wifiroam
	self: {},           // self system info
	role_ready: true,   // 角色切换后的运行态初始化是否完成（前端据此刷新）
	brdev: "br-lan",
	peers: {},          // macnorm -> AP peer (hello + report merged)
	discovered: {},     // macnorm -> unconfigured device seen
	aliases: { ver: 0, map: {}, groups: {}, redirect: {}, isolated: {}, pin: {} },
	device_index: {},   // 原始 MAC -> 设备组 ID
	device_obs: {},     // 本轮观察到的终端证据（主机名/租约/在线）
	devices: {},        // 组 ID -> 终端历史（devices.json）
	dev_dirty: false,
	dev_saved: 0,
	pin_last: {},       // macnorm -> 上次固定 AP 踢回时间
	link: null,         // SAP: outgoing channel to CAP {sock,chan,authed}
	cap_learned: null,  // CAP ip learned from hello
	events: [],         // ring buffer
	last_apply: null,   // last roam push result summary
	last_backhaul: null, // last wireless-backhaul push result summary
	last_wifi: null,    // last Wi-Fi rename push result summary
	last_guest: null,   // last guest-network push result summary
	last_offload: null, // last flow-offload push result summary
	guest_open: null,   // 访客网络当前是否在开放时段内（null = 未知）
	guest_tc_sig: "",   // 访客限速 tc 规则的签名，避免每次 tick 重建
	guest_tc_devs: [],  // 已挂了 qdisc 的访客 netdev（桥不参与桥转发路径，必须挂到 vif）
	_guest_nft_sig: "",  // 访客 nft 表（隔离 + 子AP SNAT）的签名，避免每轮重建
	_guest_zone_migrated: false, // 访客区是否已从 option network 迁移到 device+subnet
	client_seen: {},    // macnorm -> first seen ts
	client_bytes: {},   // macnorm -> 站点字节计数采样 { ts, rx, tx }（算实时速率）
	bytes_cache: {},    // ifname -> { ts, map }：1s 内复用，避免同一轮重复调用 iw
	prev_clients: null, // for join/leave event diffing; null = 首轮扫描不产事件
	wired_seen: {},     // macnorm -> 最后一次出现在 FDB 的时间（有线存活依据+防抖）
	wifi_seen: {},      // macnorm -> 最后一次作为无线站点出现的时间
	prev_owner: null,   // CAP 视角 macnorm -> 归属 AP（跨 AP 迁移事件；null = 首轮抑制）
	roam_ver_applied: 0,
	backhaul_ver_applied: 0,
	backhaul_check_ts: 0,    // CAP: 上次无线回程离线自检时间
	bh_migrated: false,      // 启动时是否发生过 relayd → WDS 配置迁移
	bh_wired_last: 0,        // SAP: 上次识别到有线回程口的时刻（抗 FDB 抖动）
	bh_wired_port: null,     // SAP: 上次承载有线的网卡名（carrier 掉即确定拔线）
	bh_recover_ts: 0,        // SAP: 上次兜底 ifup lan 的时刻
	paired_ts: 0,            // SAP: 上次配对成功的时刻（退出保护窗口）
	bh_fail: {},             // mode -> 连续自检失败轮数
	mc_snoop_saved: null,    // WDS 期间关掉 br-lan 组播 snooping 前的原值
	revoked: {},             // CAP: macnorm -> ts，已被删除的子AP
	steer_last: {},     // macnorm -> 上次 BSS Transition 引导时间
	steer_tries: {},    // macnorm -> 连续引导无果次数
	steer_low: {},      // macnorm -> 连续低于阈值的采样次数
	steer_mute: {},     // macnorm -> 强制断开后的静音截止时间
	kick_last: {},      // macnorm -> 上次强制断开时间
	roam_neighbors: [], // 全网 AP 的 802.11k 邻居报告（用于 BTM 候选列表）
	nr_fail: {},        // ifname -> 该口不支持 rrm_nr_set（只记一次日志）
	_nr_sig: "",        // CAP: 上次下发的邻居报告签名
	_nr_timer: null,    // CAP: 邻居报告同步去抖定时器
	net_names: {},      // SAP: CAP 下发的 macnorm -> { hostname, ip }（SAP 无 DHCP，名称需由 CAP 提供）
	roster: null,       // SAP: CAP 下发的全网络 AP/SSID 概览（用于开启前检查一致展示）
	cap_last_apply: null,    // SAP: CAP 下发的漫游应用结果（与主 AP 展示一致）
	cap_last_backhaul: null, // SAP: CAP 下发的回程应用结果
	ban: { enabled: false, list: [], sig: "", active: {} },
	conns: {},          // id -> 已接受的 TCP 控制通道连接
};

// ------------------------------------------------------------------ helpers
function log(msg) { printf("wifiroam: %s\n", msg); }

function macnorm(m) { return lc(replace(m ?? "", /[^0-9a-fA-F]/g, "")); }

function maccolon(mn) {
	if (length(mn) != 12) return mn;
	return uc(substr(mn,0,2)+":"+substr(mn,2,2)+":"+substr(mn,4,2)+":"+
	          substr(mn,6,2)+":"+substr(mn,8,2)+":"+substr(mn,10,2));
}

// xorshift32 伪随机（避免依赖 ucode-mod-math 的 rand/srand）
let rng_state = 0;
function srand(seed) {
	rng_state = int(seed) & 0x7fffffff;
	if (rng_state == 0) rng_state = 0x9e3779b9;
}
function rand() {
	rng_state ^= (rng_state << 13) & 0x7fffffff;
	rng_state ^= rng_state >> 17;
	rng_state ^= (rng_state << 5) & 0x7fffffff;
	return rng_state & 0x7fffffff;
}

function randhex(n) {
	let s = "";
	for (let i = 0; i < n; i++)
		s += sprintf("%x", rand() % 16);
	return s;
}

function cmd_output(cmd) {
	let f = fs.popen(cmd, "r");
	if (!f) return "";
	let out = f.read("all");
	f.close();
	return out ?? "";
}


function push_event(type, mac, info, name) {
	push(state.events, { ts: time(), type, mac: mac ?? "", name: name ?? "", info: info ?? "" });
	if (length(state.events) > MAX_EVENTS)
		state.events = slice(state.events, length(state.events) - MAX_EVENTS);
	log(sprintf("event %s %s %s %s", type, mac ?? "-", name ?? "-", info ?? ""));
}

// 终端展示名：自定义别名 > 本机/对端主机名 > 本网络名称表 > MAC
// local 传入本次已有客户端表（local_clients / peer clients），避免重复扫描
function client_name_of(mn, local) {
	let gkey = state.device_index[mn];
	let al = state.aliases.map[mn] ?? (gkey ? state.aliases.map[gkey] : null);
	if (al?.name != null && al.name != "") return al.name;

	let c = local?.[mn];
	if (c?.hostname != null && c.hostname != "") return c.hostname;

	for (let pmn, p in state.peers) {
		let pc = p.clients?.[mn];
		if (pc?.hostname != null && pc.hostname != "") return pc.hostname;
	}

	let n = state.net_names?.[mn];
	if (n?.hostname != null && n.hostname != "") return n.hostname;

	return maccolon(mn);
}

function field_after(words, key) {
	let i = index(words, key);
	return i >= 0 ? words[i + 1] : null;
}

// 版本号只增不减：两次改动落在同一秒时 time() 相同，子 AP 的
// `ver > 本地 ver` 判断会丢掉后一次下发（别名/固定 AP 在成员 AP 上不更新）。
function alias_bump() {
	let ver = time();
	let old = int(state.aliases.ver ?? 0);
	state.aliases.ver = ver > old ? ver : old + 1;
	return state.aliases.ver;
}

// 供 nft 自愈检查使用：表是否还存在于内核（fw4 restart/stop 会清空整张规则集）
function nft_table_exists(name) {
	return trim(cmd_output(sprintf("nft list table inet %s 2>/dev/null", name))) != "";
}

// 每分钟核对一次自建 nft 表是否还在；丢了返回 true，由调用方清签名后重建。
// 必须按表名分别计时：ban 与 guest 的检查在同一个 tick 里先后执行，
// 共用时间戳的话后者永远会被前者刷新掉而轮不到检查。
function nft_table_lost(name) {
	let now = time();
	state._nft_check ??= {};
	if (now - int(state._nft_check[name] ?? 0) < 60) return false;
	state._nft_check[name] = now;
	if (nft_table_exists(name)) return false;
	log("nft: table " + name + " missing, rebuilding");
	return true;
}

// ------------------------------------------------------------- uci handling
function load_config() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	state.cfg = {
		enabled: cur.get("wifiroam", "core", "enabled") != "0",
		role: cur.get("wifiroam", "core", "role") ?? "unconfigured",
		token: cur.get("wifiroam", "core", "token") ?? "",
		cap_ip: cur.get("wifiroam", "core", "cap_ip") ?? "",
		name: cur.get("wifiroam", "core", "name") ?? "",
	};
	state.roam_ver_applied = int(cur.get("wifiroam", "roam", "config_ver") ?? "0");
	state.backhaul_ver_applied = int(cur.get("wifiroam", "backhaul", "config_ver") ?? "0");
	let aver = int(cur.get("wifiroam", "alias_sync", "ver") ?? "0");
	if (aver > state.aliases.ver) state.aliases.ver = aver;
}

function save_config() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	cur.set("wifiroam", "core", "role", state.cfg.role);
	cur.set("wifiroam", "core", "token", state.cfg.token);
	cur.set("wifiroam", "core", "cap_ip", state.cfg.cap_ip);
	cur.set("wifiroam", "core", "name", state.cfg.name);
	cur.commit("wifiroam");
}

function rssi_preset(profile) {
	return { aggressive: -62, balanced: -70, conservative: -78 }[profile] ?? -70;
}

function current_roam_cfg() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	let ssids = [];
	let raw = cur.get("wifiroam", "roam", "ssids");
	if (type(raw) == "array") ssids = raw;
	else if (type(raw) == "string" && raw != "") ssids = [ raw ];
	let profile = cur.get("wifiroam", "roam", "rssi_profile") ?? "balanced";
	if (index([ "aggressive", "balanced", "conservative", "custom" ], profile) < 0)
		profile = "balanced";
	let threshold = int(cur.get("wifiroam", "roam", "rssi_threshold") ?? rssi_preset(profile));
	if (profile != "custom") threshold = rssi_preset(profile);
	if (threshold > -30) threshold = -30;
	if (threshold < -95) threshold = -95;
	return {
		enabled: cur.get("wifiroam", "roam", "enabled") == "1",
		ssids,
		r_fast: cur.get("wifiroam", "roam", "r_fast") != "0",
		ft_mode: cur.get("wifiroam", "roam", "ft_mode") ?? "simple",
		ft_over_ds: cur.get("wifiroam", "roam", "ft_over_ds") != "0",
		k_neighbor: cur.get("wifiroam", "roam", "k_neighbor") != "0",
		k_beacon: cur.get("wifiroam", "roam", "k_beacon") != "0",
		v_bss_transition: cur.get("wifiroam", "roam", "v_bss_transition") != "0",
		rssi_profile: profile,
		rssi_threshold: threshold,
		config_ver: int(cur.get("wifiroam", "roam", "config_ver") ?? "0"),
	};
}

// 漫游配置内容签名：SAP 上报本地已落盘配置的签名，CAP 据此判断是否与主 AP 一致。
// 只比 ver 无法发现历史遗留的不一致（旧版 SAP 只落盘 ver/enabled，其他字段仍是默认值）。
function roam_sig(r) {
	return sha256(sprintf("%d|%s|%d|%s|%d|%d|%d|%d|%s|%d",
		r.enabled ? 1 : 0, join(",", r.ssids ?? []), r.r_fast ? 1 : 0,
		r.ft_mode ?? "simple",
		r.ft_over_ds ? 1 : 0, r.k_neighbor ? 1 : 0, r.k_beacon ? 1 : 0,
		r.v_bss_transition ? 1 : 0, r.rssi_profile ?? "balanced",
		r.rssi_threshold ?? rssi_preset(r.rssi_profile)));
}

// 旧配置迁移：早期版本没有 backhaul.mode，补成 auto；
// relayd 回程已下线，保留 relayd 的配置一次性改成 WDS 并重新下发，
// 否则残留的 relayd 形态回程接口不会带 wds/4addr，升级后建不起链路。
function backhaul_migrate() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	if (cur.get("wifiroam", "backhaul") == null) return false;
	let mode = cur.get("wifiroam", "backhaul", "mode");
	if (mode == null) {
		cur.set("wifiroam", "backhaul", "mode", "auto");
		cur.commit("wifiroam");
		log("migrated backhaul mode to auto");
		return false;
	}
	let active = cur.get("wifiroam", "backhaul", "active_mode") ?? "";
	if (mode != "relayd" && active != "relayd") return false;
	if (mode == "relayd") cur.set("wifiroam", "backhaul", "mode", "wds");
	if (active == "relayd")
		cur.set("wifiroam", "backhaul", "active_mode", "wds");
	cur.commit("wifiroam");
	log("migrated backhaul mode relayd -> wds");
	return (cur.get("wifiroam", "backhaul", "enabled") ?? "0") == "1";
}

function current_backhaul_cfg() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	let mode = cur.get("wifiroam", "backhaul", "mode") ?? "auto";
	let active = cur.get("wifiroam", "backhaul", "active_mode") ?? "";
	// relayd 回程已下线：旧配置里的 relayd 一律迁移到 WDS，
	// 避免升级后拿到一个不再有下发分支的模式。
	if (mode != "auto" && mode != "mesh" && mode != "wds" &&
	    mode != "wired_only")
		mode = "wds";
	if (active != "" && active != "mesh" && active != "wds" &&
	    active != "wired_only")
		active = "wds";
	return {
		enabled: cur.get("wifiroam", "backhaul", "enabled") == "1",
		ssid: cur.get("wifiroam", "backhaul", "ssid") ?? BACKHAUL_DEFAULT_SSID,
		key: cur.get("wifiroam", "backhaul", "key") ?? "",
		device: cur.get("wifiroam", "backhaul", "device") ?? "",
		mode: mode,
		active_mode: active,
		channel: cur.get("wifiroam", "backhaul", "channel") ?? "",
		band: cur.get("wifiroam", "backhaul", "band") ?? "",
		config_ver: int(cur.get("wifiroam", "backhaul", "config_ver") ?? "0"),
	};
}

// ------------------------------------------------------------ alias storage
// 设备组 ID 形如 g<12hex>，未分组终端仍以 12 位 MAC 作为键。
function devnorm(v) {
	let s = lc(trim(v ?? ""));
	if (match(s, /^g[0-9a-f]{12}$/)) return s;
	return macnorm(s);
}

function device_key(v) {
	let key = devnorm(v);
	if (substr(key, 0, 1) == "g") {
		let guard = 0;
		while (state.aliases.redirect[key] && guard++ < 16)
			key = state.aliases.redirect[key];
		return key;
	}
	return state.device_index[key] ?? key;
}

function device_reindex() {
	state.aliases.groups ??= {};
	state.aliases.redirect ??= {};
	state.aliases.isolated ??= {};
	state.aliases.map ??= {};
	state.device_index = {};
	for (let gid, g in state.aliases.groups) {
		let target = gid, guard = 0;
		while (state.aliases.redirect[target] && guard++ < 16)
			target = state.aliases.redirect[target];
		for (let mn in keys(g.members ?? {}))
			state.device_index[mn] = target;
	}
	// 固定 AP 记录跟随设备组迁移，避免分组变化后设置丢失
	state.aliases.pin ??= {};
	for (let k in keys(state.aliases.pin)) {
		let nk = device_key(k);
		if (nk == k) continue;
		if (state.aliases.pin[nk] == null) state.aliases.pin[nk] = state.aliases.pin[k];
		delete state.aliases.pin[k];
	}
}

function device_members_of(v) {
	let key = device_key(v);
	let g = state.aliases.groups[key];
	if (g) return sort(keys(g.members ?? {}));
	let mn = macnorm(key);
	return length(mn) == 12 ? [ mn ] : [];
}

function device_alias_of(v) {
	let key = device_key(v);
	let al = state.aliases.map[key];
	if (al) return al;
	let mn = macnorm(v);
	al = state.aliases.map[mn];
	if (al) return al;
	for (let member in device_members_of(key)) {
		al = state.aliases.map[member];
		if (al) return al;
	}
	return null;
}

function mac_is_random(mn) {
	return length(mn) == 12 && index([ "2", "6", "a", "e" ], substr(mn, 1, 1)) >= 0;
}

function alias_load() {
	try {
		let data = json(fs.readfile(ALIAS_PATH));
		if (type(data) == "object") {
			state.aliases.map = data.map ?? {};
			state.aliases.groups = data.groups ?? {};
			state.aliases.redirect = data.redirect ?? {};
			state.aliases.isolated = data.isolated ?? {};
			state.aliases.pin = data.pin ?? {};
			if ((data.ver ?? 0) > state.aliases.ver)
				state.aliases.ver = data.ver;
		}
	} catch (e) { /* first boot */ }
	device_reindex();
}

function alias_save() {
	fs.mkdir(ALIAS_DIR);
	fs.writefile(ALIAS_PATH, sprintf("%.J", state.aliases));
	let cur = uci.cursor();
	cur.load("wifiroam");
	cur.set("wifiroam", "alias_sync", "ver", "" + state.aliases.ver);
	cur.commit("wifiroam");
}

function revoked_load() {
	try {
		let data = json(fs.readfile(REVOKED_PATH) ?? "{}");
		if (type(data) == "object") state.revoked = data;
	} catch (e) { /* first boot */ }
}

function revoked_save() {
	fs.mkdir(ALIAS_DIR);
	fs.writefile(REVOKED_PATH, sprintf("%.J", state.revoked));
}

function revoked_add(mn) {
	if (length(mn) != 12) return;
	state.revoked[mn] = time();
	revoked_save();
}

function revoked_del(mn) {
	if (state.revoked[mn] == null) return;
	delete state.revoked[mn];
	revoked_save();
}

// 把设备名同步为系统主机名：写 UCI system 持久化并立即生效。
function hostname_apply(name) {
	name = trim(name ?? "");
	if (name == "") return false;
	if (name != state.self.hostname) {
		let cur = uci.cursor();
		cur.load("system");
		if (cur.get("system", "@system[0]") != null) {
			cur.set("system", "@system[0]", "hostname", name);
			cur.commit("system");
		}
		fs.writefile("/proc/sys/kernel/hostname", name + "\n");
		state.self.hostname = name;
		log(sprintf("hostname -> %s", name));
	}
	// 未单独设置节点名时，插件显示名跟随主机名
	state.self.name = state.cfg.name != "" ? state.cfg.name : name;
	return true;
}

function push_hostname_to(mn, name) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return false;
	try {
		p.chan.defer({
			method: "set_hostname", data: { name: name },
			data_cb: function() {}, cb: function() {},
		});
		return true;
	} catch (e) { return false; }
}

// 拓扑页改名：本机直接改主机名，成员 AP 通过控制通道下发。
function hostname_sync(mn, name) {
	name = trim(name ?? "");
	if (name == "" || length(mn) != 12) return false;
	if (mn == macnorm(state.self.mac)) return hostname_apply(name);
	return push_hostname_to(mn, name);
}

function alias_apply(mac, name, icon, note) {
	let raw = devnorm(mac);
	let mn = device_key(raw);
	if (length(mn) != 12 && !match(mn, /^g[0-9a-f]{12}$/)) return false;
	let old_name = state.aliases.map[mn]?.name ?? "";
	if ((name ?? "") == "" && !icon && !note)
		delete state.aliases.map[mn];
	else
		state.aliases.map[mn] = {
			name: name ?? "", icon: icon ?? null, note: note ?? null,
		};
	// 清理同一组旧 MAC 别名，避免轮询时新旧名称互相覆盖
	if (substr(mn, 0, 1) == "g") {
		for (let member in device_members_of(mn)) {
			if (member != raw) delete state.aliases.map[member];
		}
	}
	alias_bump();
	alias_save();
	// 改名同时同步该设备的主机名（主/子 AP 都生效）
	if ((name ?? "") != "" && (name ?? "") != old_name)
		hostname_sync(mn, name);
	return true;
}

function pin_of(mn) {
	let pin = state.aliases.pin;
	if (!pin) return null;
	return pin[device_key(mn)] ?? pin[mn] ?? null;
}

function pin_apply(mac, ap) {
	let key = device_key(mac);
	if (length(key) != 12 && !match(key, /^g[0-9a-f]{12}$/))
		return { ok: false, error: "invalid_mac" };
	let self_mn = macnorm(state.self.mac);
	ap = trim(ap ?? "");
	if (ap != "" && length(macnorm(ap)) != 12)
		return { ok: false, error: "invalid_ap" };
	ap = ap == "" ? "" : macnorm(ap);
	if (ap != "" && ap != self_mn && !state.peers[ap])
		return { ok: false, error: "unknown_ap" };
	state.aliases.pin ??= {};
	if (ap == "") delete state.aliases.pin[key];
	else state.aliases.pin[key] = ap;
	alias_bump();
	alias_save();
	return { ok: true, mac: key, ap };
}

function alias_broadcast() {
	if (state.cfg.role != "cap") return;
	for (let mn, p in state.peers) {
		if (!p.authed || !p.chan) continue;
		try {
			p.chan.defer({
				method: "push_aliases",
				data: { aliases: state.aliases },
				data_cb: function() {}, cb: function() {},
			});
		} catch (e) {
			p.authed = false;
			p.chan = null;
			if (p.conn) { let c = p.conn; p.conn = null; conn_close(c); }
		}
	}
}

// 未组网设备常用 WAN 口接在主路由网段，配对 TCP/UDP 会落在 WAN
// 区域。仅在 unconfigured 角色临时放行 50607/50608，配对完成后删除。
function pair_firewall_sync() {
	let cur = uci.cursor();
	cur.load("firewall");
	let has_wan = false;
	cur.foreach("firewall", "zone", function(z) {
		if (z.name == "wan") has_wan = true;
	});
	let sid = "wifiroam_pair";
	let want = state.cfg.role == "unconfigured" && has_wan;
	let have = cur.get("firewall", sid);
	let changed = false;
	if (!want) {
		if (have != null) {
			cur.delete("firewall", sid);
			changed = true;
		}
	} else {
		if (have == null) {
			cur.set("firewall", sid, "rule");
			changed = true;
		}
		let opts = {
			name: "wifiroam pairing",
			src: "wan",
			proto: [ "tcp", "udp" ],
			dest_port: [ "50607", "50608" ],
			target: "ACCEPT",
			family: "ipv4",
			enabled: "1",
		};
		for (let k, v in opts) {
			if (sprintf("%J", cur.get("firewall", sid, k)) != sprintf("%J", v)) {
				cur.set("firewall", sid, k, v);
				changed = true;
			}
		}
	}
	if (changed) {
		cur.commit("firewall");
		// 异步重载：fw4 在部分机型上要几秒，同步执行会阻塞守护进程
		// 启动/ubus 注册，期间所有页面请求都会一直转圈。
		cmd_output("( /etc/init.d/firewall reload >/dev/null 2>&1 ) &");
	}
}

// ------------------------------------------------- flow offloading (network)
// 软件与硬件 offload 必须一起改：只关 hw 时软件 flowtable 依然会绕过规则。
// 值未变化时不 reload，避免跨 AP 每次同步都重建 flowtable 打断在用连接。
function offload_apply(on) {
	let cur = uci.cursor();
	cur.load("firewall");
	if (cur.get("firewall", "@defaults[0]") == null) return false;
	let want = on ? "1" : "0";
	if (cur.get("firewall", "@defaults[0]", "flow_offloading") == want &&
	    cur.get("firewall", "@defaults[0]", "flow_offloading_hw") == want)
		return true;
	cur.set("firewall", "@defaults[0]", "flow_offloading", want);
	cur.set("firewall", "@defaults[0]", "flow_offloading_hw", want);
	cur.commit("firewall");
	// reload 会重建 flowtable，已 offload 的旧流随之清空，避免规则长期不生效。
	// 异步执行：fw4 在部分机型上要几秒，同步会卡住 ubus 和页面。
	cmd_output("( /etc/init.d/firewall reload >/dev/null 2>&1 ) &");
	return true;
}

// ---------------------------------------------------------- self / sys info
// 由 LAN ip/mask 计算定向广播地址。网关设备默认路由走 WAN，
// 发 255.255.255.255 会被路由到 WAN 侧，必须用定向广播才能落在 LAN。
function lan_broadcast(ip, mask) {
	let parts = split(ip ?? "", ".");
	if (length(parts) != 4) return "255.255.255.255";
	let v = 0;
	for (let p in parts) v = (v << 8) | (int(p) & 255);
	let m = int(mask);
	// ucode 无 >>> 运算符；0xffffffff 在 int64 下为正数，>> 等效逻辑右移
	// 边界：/0 的主机位是全部 32 位，/32 没有主机位（不能落到默认的 0xff）
	let hostmask = m <= 0 ? 0xffffffff : (m >= 32 ? 0 : (0xffffffff >> m));
	let b = (v | hostmask) & 0xffffffff;
	return sprintf("%d.%d.%d.%d", (b >> 24) & 255, (b >> 16) & 255,
	               (b >> 8) & 255, b & 255);
}

// 本机所有网络接口 MAC：用于把 AP 自身的接口（如无线回程 STA 口）
// 从"下挂终端"中排除，避免 AP 被同时计为终端导致数量虚高
function local_iface_macs() {
	let out = {};
	for (let f in fs.glob("/sys/class/net/*/address")) {
		if (index(f, "/lo/") >= 0) continue;
		let m = macnorm(trim(fs.readfile(f) ?? ""));
		if (length(m) == 12 && m != "000000000000") out[m] = true;
	}
	return out;
}

function detect_self() {
	let st = ubusc.call("network.interface.lan", "status");
	let dev = st?.device ?? st?.l3_device ?? "br-lan";
	state.brdev = dev;
	let ip = st?.["ipv4-address"]?.[0]?.address ?? null;
	let mask = st?.["ipv4-address"]?.[0]?.mask ?? 24;
	state.bcast = lan_broadcast(ip, mask);
	let mac = trim(fs.readfile(`/sys/class/net/${dev}/address`) ?? "");
	if (length(macnorm(mac)) != 12) {
		for (let f in fs.glob("/sys/class/net/*/address")) {
			if (index(f, "/lo/") >= 0) continue;
			let m = trim(fs.readfile(f) ?? "");
			if (length(macnorm(m)) == 12) { mac = m; break; }
		}
	}
	let rel = fs.readfile("/etc/openwrt_release") ?? "";
	let fw = "OpenWrt";
	let m = match(rel, /DISTRIB_DESCRIPTION='([^']+)'/);
	if (m) fw = m[1];

	state.self = {
		mac: uc(mac),
		ip,
		hostname: trim(fs.readfile("/proc/sys/kernel/hostname") ?? "OpenWrt"),
		model: trim(fs.readfile("/tmp/sysinfo/model") ?? "OpenWrt device"),
		firmware: fw,
		nonce: randhex(16),
		ifaces: local_iface_macs(),
	};
	state.self.name = state.cfg.name != "" ? state.cfg.name : state.self.hostname;
	log(sprintf("self: %s %s %s", state.self.mac, state.self.ip ?? "?", state.self.name));
}

// 无线回程检测：优先看本插件托管的 STA 接口，其次看其它已关联的 STA。
// 仅当 STA 真实关联（iw link 显示 Connected）才算无线上行，避免把
// "配置了但没连上" 的接口误报成回程。
function wireless_uplink() {
	let ws = ubusc.call("network.wireless", "status") ?? {};
	let fallback = null;
	for (let rname, r in ws) {
		for (let ifc in r.interfaces ?? []) {
			if (ifc.config?.mode != "sta" || !ifc.ifname) continue;
			let link = cmd_output(sprintf("iw dev %s link 2>/dev/null", ifc.ifname));
			if (index(link, "Connected to") < 0) continue;
			let m = match(link, /Connected to ([0-9a-fA-F:]+)/);
			let s = match(link, /signal:\s*(-?[0-9]+)/);
			let info = {
				type: "wireless", port: ifc.ifname,
				ssid: ifc.config?.ssid ?? null,
				bssid: m ? lc(m[1]) : null,
				rssi: s ? int(s[1]) : null,
			};
			if (ifc.section == BACKHAUL_SECTION) return info;
			if (!fallback) fallback = info;
		}
	}
	return fallback;
}

function detect_uplink_scan() {
	let out = cmd_output("ip route show default 2>/dev/null");
	let words = split(trim(split(out, "\n")[0] ?? ""), " ");
	let gw = field_after(words, "via");
	let dev = field_after(words, "dev");
	let wireless = dev && (fs.access(`/sys/class/net/${dev}/wireless`) ||
	                       index(dev, "wlan") == 0 || index(dev, "wl") == 0);
	let wl = wireless_uplink();
	// 只有 WDS 上联口真的在桥里才算无线上行。网线在位时 STA 会保持关联但被
	// 摘出 br-lan（见 backhaul_sta_bridge），流量实际走网线；此时继续报
	// wireless 会让成员表一直显示「无线」，看起来像没判断有线。
	let bh_if = backhaul_ifname();
	let bh_bridged = bh_if != "" &&
		fs.access("/sys/class/net/" + state.brdev + "/brif/" + bh_if);
	if (wl && (wl.port == BACKHAUL_SECTION ||
	    (current_backhaul_cfg().enabled && bh_bridged)))
		return { type: "wireless", port: wl.port, gw, ssid: wl.ssid,
		         bssid: wl.bssid, rssi: wl.rssi };
	return { type: wireless ? "wireless" : "wired", port: dev, gw };
}

// detect_uplink 要 fork ip、逐个 STA 口跑 iw link，还会读 UCI；拓扑页每次
// 轮询都会调用（build_topology / self_info）。上联方式不会秒级变化，
// 2s 内直接复用上一次的结果。
function detect_uplink() {
	let now = time();
	let c = state._uplink_cache;
	if (c && now - c.ts <= 2) return c.info;
	let info = detect_uplink_scan();
	state._uplink_cache = { ts: now, info };
	return info;
}

function self_uptime() {
	return int(split(trim(fs.readfile("/proc/uptime") ?? "0"), " ")[0]);
}

// 本机全部 AP 口（含 disabled）：disabled 也返回，供主 AP 判断子 AP
// 是否真的在广播统一 SSID（出厂/中继模式可能把 AP 口关掉）。
function wifi_ifaces_all() {
	let out = [];
	// UCI wifi-iface section -> 实际接口名（hostapd ubus 对象按接口名命名）
	let im = {};
	let ws = ubusc.call("network.wireless", "status");
	for (let rn, r in ws ?? {})
		for (let ifc in r.interfaces ?? {})
			if (ifc.section && ifc.ifname)
				im[ifc.section] = ifc.ifname;
	let cur = uci.cursor();
	cur.load("wireless");
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.mode && s.mode != "ap") return;
		if (s.wifiroam_guest == "1") return;   // 访客口不算主人网络
		if (s[".name"] == BACKHAUL_SECTION) return; // 无线回程口不在界面展示
		push(out, {
			ssid: s.ssid ?? "",
			encryption: s.encryption ?? "none",
			band: cur.get("wireless", s.device, "band") ?? "?",
			device: s.device,
			section: s[".name"],
			ifname: im[s[".name"]] ?? null,
			disabled: (s.disabled ?? "0") == "1",
		});
	});
	return out;
}

function wifi_ifaces() {
	let out = [];
	for (let w in wifi_ifaces_all())
		if (!w.disabled) push(out, w);
	return out;
}

// 主 AP 当前要下发的 SSID/密码（每个频段一条，含明文 key）
function wifi_push_list() {
	let cur = uci.cursor();
	cur.load("wireless");
	let out = [], seen = {};
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.mode && s.mode != "ap") return;
		if (s.wifiroam_guest == "1") return;
		if (s[".name"] == BACKHAUL_SECTION) return;
		let band = cur.get("wireless", s.device, "band") ?? "?";
		if (seen[band]) return;
		seen[band] = true;
		push(out, { band, ssid: s.ssid ?? "", key: s.key ?? "" });
	});
	return out;
}

// 子 AP 上报的 AP 口与主 AP 管理的频段不一致（SSID 不同或口被禁用）
function wifi_ssid_mismatch(remote) {
	if (type(remote) != "array" || !length(remote)) return false;
	for (let m in wifi_ifaces()) {
		let hit = null;
		for (let r in remote)
			if ((r.band ?? "?") == (m.band ?? "?")) { hit = r; break; }
		if (!hit) continue;   // 子 AP 没有该频段（单频设备），不算不一致
		if (hit.disabled) return true;
		if ((hit.ssid ?? "") != (m.ssid ?? "")) return true;
	}
	return false;
}

function wifi_nr_scan(ifaces) {
	let out = [];
	for (let w in ifaces) {
		if (!w.ifname) continue;
		let r = ubusc.call("hostapd." + w.ifname, "rrm_nr_get_own");
		let v = r?.value;
		if (type(v) != "array" || length(v) < 3) continue;
		push(out, {
			ifname: w.ifname,
			bssid: lc(v[0] ?? ""),
			ssid: v[1] ?? w.ssid ?? "",
			nr: v[2] ?? "",
		});
	}
	return out;
}

// 本机各 AP 口的 802.11k 邻居报告（hostapd rrm_nr_get_own）。返回值的
// 第三项是十六进制邻居报告，可直接作为 802.11v BTM 的候选列表。
// 本机各口的 BSSID / 邻居报告只在无线 reload 之后才会变化，而 steer_tick
// 每 2s 就要取一次（每个 AP 口一次 ubus 调用）。5s 内、接口名列表不变时
// 直接复用上一次的结果。
function wifi_nr(ifaces) {
	ifaces ??= wifi_ifaces();
	let names = [];
	for (let w in ifaces) push(names, w.ifname ?? "");
	let key = join(",", names);
	let now = time();
	let c = state._nr_own_cache;
	if (c && c.key == key && now - c.ts <= 5) return slice(c.list);
	let list = wifi_nr_scan(ifaces);
	state._nr_own_cache = { ts: now, key: key, list: list };
	return slice(list);
}

// CAP：本机 + 所有在线子 AP 的邻居报告，构成全网的候选 BSS 列表
function member_nr() {
	let out = wifi_nr();
	for (let mn, p in state.peers) {
		if (!p.authed) continue;
		for (let e in (p.info?.nr ?? []))
			if (e?.bssid) push(out, e);
	}
	return out;
}

// 把全网邻居报告写入本机 hostapd。缺少这步时 rrm_neighbor_report 虽然
// 开启但列表为空，客户端拿不到候选 AP，只能粘在原 AP 上不漫游。
function apply_neighbors(entries) {
	if (type(entries) != "array") return false;
	let prev = state.roam_neighbors ?? [];
	state.roam_neighbors = entries;
	let own = wifi_nr();
	let ownb = {};
	for (let e in own) ownb[e.bssid] = true;
	let ok = false;
	for (let w in own) {
		let list = [];
		for (let e in entries) {
			let b = lc(e?.bssid ?? "");
			if (b == "" || ownb[b]) continue;
			if ((e.ssid ?? "") != (w.ssid ?? "")) continue;
			if ((e.nr ?? "") == "") continue;
			push(list, [ e.bssid, e.ssid ?? "", e.nr ]);
		}
		// 之前配置过而这次为空（对方 AP 离线）：也要写入空列表清掉旧条目
		if (!length(list) && !length(prev)) continue;
		let r = ubusc.call("hostapd." + w.ifname, "rrm_nr_set", { list });
		if (r == null) {
			if (!state.nr_fail?.[w.ifname]) {
				state.nr_fail ??= {};
				state.nr_fail[w.ifname] = true;
				log("rrm_nr_set unavailable on " + w.ifname);
			}
			continue;
		}
		ok = true;
	}
	return ok;
}

function neighbor_sig() {
	let parts = [];
	for (let e in member_nr())
		push(parts, sprintf("%s|%s", e.bssid ?? "", e.nr ?? ""));
	sort(parts);
	return join(",", parts);
}

// CAP：邻居报告变更去抖。子 AP 入网/离线时报告集合会变，重算一次后
// 统一推给所有成员，避免每次 report 都全量下发。
// 注意：ucode 单遍编译不提升函数声明，push_neighbors_all 必须定义在
// 本函数之前，否则定时器回调会报 access to undeclared variable。
function push_neighbors_all() {
	let nr = member_nr();
	apply_neighbors(nr);
	state._nr_sig = neighbor_sig();
	for (let mn, p in state.peers) {
		if (!p.authed || !p.chan) continue;
		try {
			p.chan.defer({
				method: "push_neighbors", data: { neighbors: nr },
				data_cb: function() {}, cb: function() {},
			});
		} catch (e) {}
	}
}

function schedule_neighbor_sync() {
	if (state.cfg.role != "cap" || state._nr_timer) return;
	state._nr_timer = uloop.timer(1500, function() {
		state._nr_timer = null;
		if (state.cfg.role != "cap" || !current_roam_cfg().enabled) return;
		if (neighbor_sig() == state._nr_sig) return;
		push_neighbors_all();
	});
}

function push_neighbors_to(mn) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return false;
	try {
		p.chan.defer({
			method: "push_neighbors", data: { neighbors: member_nr() },
			data_cb: function() {}, cb: function() {},
		});
		return true;
	} catch (e) { return false; }
}

// hostapd 重启或无线 reload 会清空运行时的邻居报告库；周期补写一次，
// 保证终端随时都能通过 802.11k 拿到候选 AP。
function neighbor_keepalive() {
	if (!length(state.roam_neighbors)) return;
	if (!current_roam_cfg().enabled) return;
	apply_neighbors(state.roam_neighbors);
}

function self_info() {
	let all = wifi_ifaces_all();
	let en = [];
	let bh = current_backhaul_cfg();
	for (let w in all)
		if (!w.disabled) push(en, w);
	return {
		mac: state.self.mac, ip: state.self.ip,
		name: state.self.name, hostname: state.self.hostname,
		model: state.self.model, firmware: state.self.firmware,
		role: state.cfg.role, uptime: self_uptime(),
		ifaces: state.self.ifaces ?? {},
		wifi: en, wifi_all: all,
		uplink: detect_uplink(),
		nr: wifi_nr(en),
		// 字段名 bh_mode / bh_channel 是协议的一部分（主 AP 与前端都在读），
		// 只把原来重复读取两次回程配置合并成一次
		bh_mode: bh.active_mode,
		bh_channel: bh.channel,
	};
}

// ------------------------------------------------------- Wi-Fi 前台设置
// 读取本机所有 AP 口的 SSID / 是否设了密码，供「无线设置」表单回填。
// unified 表示「多频合一」：所有 AP 口同名且同密码（密码不对外返回）
function wifi_summary() {
	let cur = uci.cursor();
	cur.load("wireless");
	let ifaces = [];
	let has_key = false;
	let unified = true;
	let first_ssid = null, first_key = null;
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.mode && s.mode != "ap") return;
		if (s.wifiroam_guest == "1") return;   // 访客网络有独立面板，不参与多频合一判断
		// 无线回程的隐藏 AP 由回程配置单独管理，不算前台网络
		if (s[".name"] == BACKHAUL_SECTION) return;
		let ssid = s.ssid ?? "";
		let key = s.key ?? "";
		push(ifaces, {
			section: s[".name"], device: s.device, ssid: ssid,
			encryption: s.encryption ?? "none",
			band: cur.get("wireless", s.device, "band") ?? "?",
		});
		if (key != "") has_key = true;
		if (first_ssid == null) { first_ssid = ssid; first_key = key; }
		else if (ssid != first_ssid || key != first_key) unified = false;
	});
	let first = ifaces[0];
	// 只显示第一组 SSID，多口不一致时标记出来，避免把不同 SSID 合并成假象
	let mixed = false;
	for (let i in ifaces)
		if (i.ssid != (first?.ssid ?? "")) mixed = true;
	return {
		ssid: first?.ssid ?? "", has_key: has_key, mixed: mixed,
		unified: unified, ifaces: ifaces,
	};
}

// 改本机全部 AP 口的 SSID 与密码。ssids = [{ band, ssid, key }]，同频段的接口取同名同密码。
// 某一项的 key 为空表示该频段只改名称、不动密码。无线重启放在后台：
// 前端请求先返回，避免重启把连接断开导致界面误判失败。
function apply_wifi_local(ssids) {
	let cur = uci.cursor();
	cur.load("wireless");
	// n 只统计「值真的变了」的写入，并决定要不要重启无线；seen 是本机管理的
	// AP 口数量，决定 ok。原来每个 AP 口无条件 n++，配置一个字没改也会让
	// 整个网络的所有 AP 重启一次无线（全部终端掉线重连）。
	let n = 0, seen = 0;
	let put = function(sid, key, val) {
		if (sprintf("%J", cur.get("wireless", sid, key)) == sprintf("%J", val))
			return;
		cur.set("wireless", sid, key, val);
		n++;
	};
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.mode && s.mode != "ap") return;
		if (s.wifiroam_guest == "1") return;   // 访客口由访客面板单独管理
		// 回程隐藏 AP 的 SSID/密码属于回程配置，跟前台改名解耦；
		// 之前它被当作普通 AP 口一起改掉，子 AP 就再也找不到回程 SSID。
		// 顺手按当前回程配置修复一次已被改坏的值（无需再保存回程）。
		if (s[".name"] == BACKHAUL_SECTION) {
			let bh = current_backhaul_cfg();
			if (!bh.enabled ||
			    bh.active_mode != "wds")
				return;
			// 回程为开放网络（无口令）时不比较 key，否则每次保存都会误判为
			// 不一致并触发一次多余的无线重启
			let key_bad = bh.key != "" && (s.key ?? "") != bh.key;
			if ((s.ssid ?? "") != bh.ssid || key_bad) {
				put(s[".name"], "ssid", bh.ssid);
				if (bh.key != "") put(s[".name"], "key", bh.key);
			}
			if ((s.hidden ?? "0") != "1")
				put(s[".name"], "hidden", "1");
			return;
		}
		seen++;
		let band = cur.get("wireless", s.device, "band") ?? "?";
		let want = null;
		for (let it in ssids)
			if (it.band == band) want = it;
		if (want != null && want.ssid != "") {
			// 出厂/中继模式可能把 AP 口甚至射频置为 disabled，且仍是默认
			// SSID：只改 SSID 不会发射，子 AP 等于没广播，终端全留在主 AP。
			// 仅在「原本不是目标 SSID」时顺手启用，避免覆盖用户主动关闭的频段。
			if ((s.ssid ?? "") != want.ssid) {
				if ((s.disabled ?? "0") == "1")
					put(s[".name"], "disabled", "0");
				if (cur.get("wireless", s.device, "disabled") == "1")
					cur.set("wireless", s.device, "disabled", "0");
			}
			put(s[".name"], "ssid", want.ssid);
		}
		if (want != null && want.key != "") {
			put(s[".name"], "key", want.key);
			// 开放网络加密为 none/空时补上 WPA2，否则设了密码也不生效
			let enc = s.encryption ?? "";
			if (enc == "" || enc == "none")
				put(s[".name"], "encryption", "psk2");
		}
	});
	cur.commit("wireless");
	// 用 uloop.process 起后台 reload：cmd_output 走 popen，read("all") 要等
	// 管道 EOF，一旦子进程继承了写端就会把单线程守护进程卡住，ubus 全部
	// 无响应，页面一直转圈。uloop.process 是真正的异步 fork。
	if (n > 0)
		uloop.process("/bin/sh",
			[ "-c", "sleep 2; /sbin/wifi reload >/dev/null 2>&1" ], null,
			function() {});
	return { ok: seen > 0, count: n };
}

// 漫游组里记录的 SSID 必须跟着改名，否则 802.11k/v/r 会因找不到同名 SSID 失效。
// pairs = [{ old, new }]：按「旧名 -> 新名」替换，并把仍是新名的条目补齐，
// 避免两个频段同名时连续重命名把另一个频段的组从列表里挤掉。
function roam_rename_ssids(pairs) {
	let hit = 0;
	for (let p in pairs)
		if (p.old != "" && p.old != p.new) hit++;
	if (hit == 0) return;

	let cur = uci.cursor();
	cur.load("wifiroam");
	let raw = cur.get("wifiroam", "roam", "ssids") ?? [];
	let list = [];
	if (type(raw) == "array") list = raw;
	else if (raw != "") list = [ raw ];

	let out = [];
	for (let s in list) {
		let mapped = s;
		for (let p in pairs)
			if (p.old == s && p.new != "") { mapped = p.new; break; }
		push(out, mapped);
	}
	for (let p in pairs)
		if (p.new != "" && index(out, p.new) < 0) push(out, p.new);
	// 两个频段并成一组合一时，替换后可能留下重复项
	let dedup = [];
	for (let s in out)
		if (index(dedup, s) < 0) push(dedup, s);
	cur.set("wifiroam", "roam", "ssids", dedup);
	cur.commit("wifiroam");
}

// ------------------------------------------------------- 访客网络
// 每台 AP 建一个独立访客子网（172.16.10.0/24）+ 自己的 DHCP + 隔离防火墙区。
// 主AP 保存后把 SSID/密码/限速/时段推给已配对 AP，各 AP 本地落地。
function hhmm_minutes(s) {
	let f = split(trim(s ?? ""), ":");
	if (length(f) != 2) return null;
	let h = int(f[0]), m = int(f[1]);
	if (h < 0 || h > 23 || m < 0 || m > 59) return null;
	return h * 60 + m;
}

function now_minutes() {
	// 直接取本地时间，不再为「现在是几点」fork 一个 date 进程
	// （访客网络每次 tick / 每个请求都会走到这里）
	let lt = localtime(time());
	return hhmm_minutes(sprintf("%02d:%02d", int(lt.hour), int(lt.min))) ?? 0;
}

function guest_cfg() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	return {
		enabled: cur.get("wifiroam", GUEST_SECTION, "enabled") == "1",
		ssid: cur.get("wifiroam", GUEST_SECTION, "ssid") ?? GUEST_DEFAULT_SSID,
		key: cur.get("wifiroam", GUEST_SECTION, "key") ?? "",
		bandwidth: int(cur.get("wifiroam", GUEST_SECTION, "bandwidth") ?? "0"),
		schedule: cur.get("wifiroam", GUEST_SECTION, "schedule") == "1",
		start: cur.get("wifiroam", GUEST_SECTION, "start") ?? "08:00",
		end: cur.get("wifiroam", GUEST_SECTION, "end") ?? "23:00",
		allow_lan: cur.get("wifiroam", GUEST_SECTION, "allow_lan") == "1",
		ver: int(cur.get("wifiroam", GUEST_SECTION, "config_ver") ?? "0"),
	};
}

// 开放时段判断：start <= end 为当天区间，否则视为跨零点（如 22:00-07:00）
function guest_open_now(cfg) {
	if (!cfg.enabled) return false;
	if (!cfg.schedule) return true;
	let a = hhmm_minutes(cfg.start), b = hhmm_minutes(cfg.end);
	if (a == null || b == null) return true;
	let t = now_minutes();
	if (a <= b) return t >= a && t < b;
	return t >= a || t < b;
}

function guest_summary() {
	let g = guest_cfg();
	let cur = uci.cursor();
	cur.load("wireless");
	let ifaces = [], open = guest_open_now(g);
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.wifiroam_guest != "1") return;
		push(ifaces, {
			section: s[".name"], device: s.device,
			band: cur.get("wireless", s.device, "band") ?? "?",
			disabled: s.disabled == "1",
		});
	});
	return {
		role: state.cfg.role,
		enabled: g.enabled, ssid: g.ssid, has_key: g.key != "",
		bandwidth: g.bandwidth,
		schedule: g.schedule, start: g.start, end: g.end,
		allow_lan: g.allow_lan, open: open, ifaces: ifaces,
		last: state.last_guest ?? null,
	};
}

function mask_prefix(m) {
	if (index(m ?? "", ".") < 0) return int(m ?? "24");
	let parts = split(m, ".");
	let bits = 0;
	for (let i = 0; i < 4; i++) {
		let v = int(parts[i] ?? "0");
		for (let b = 7; b >= 0; b--) {
			if (v & (1 << b)) bits++;
			else return bits;
		}
	}
	return bits;
}

// "192.168.0.1" + "255.255.255.0" -> "192.168.0.0/24"
function ipv4_cidr(ipmask, mask) {
	let a = split(ipmask ?? "", "/");
	let ip = a[0];
	let prefix = (a[1] != null && a[1] != "") ? int(a[1]) : mask_prefix(mask ?? "255.255.255.0");
	let host = 32 - prefix;
	if (host < 0) host = 0;
	if (host > 31) host = 31;
	let parts = split(ip, ".");
	let ipint = 0;
	for (let i = 0; i < 4; i++) ipint = (ipint * 256) + int(parts[i] ?? "0");
	let div = 1 << host;
	let net = ipint - (ipint % div);
	let o = [];
	let v = net;
	for (let i = 0; i < 4; i++) { push(o, "" + (v % 256)); v = int(v / 256); }
	return sprintf("%s.%s.%s.%s/%d", o[3], o[2], o[1], o[0], prefix);
}

function guest_lan_info() {
	let cur = uci.cursor();
	cur.load("network");
	/* lan 的 ipaddr 可能是 list（本机即 list ipaddr），get() 会返回数组。
	   注意 get_first 的第二参数是 section 类型（interface）而不是段名，
	   这里统一用 get + 数组取首值最稳妥 */
	let pick = function(v) {
		if (type(v) == "array") return v[0];
		return v;
	};
	let ip = pick(cur.get("network", "lan", "ipaddr")) ?? "192.168.0.1";
	let nm = pick(cur.get("network", "lan", "netmask")) ?? "255.255.255.0";
	let gw = pick(cur.get("network", "lan", "gateway"));
	return {
		cidr: ipv4_cidr(ip, nm),
		ip: split(ip, "/")[0],
		gw: gw != null ? split(gw, "/")[0] : state.self.ip,
	};
}

// 已配置的访客 BSS 内核接口名（如 phy0-ap1）。netdev 名不固定，必须按
// SSID 反查，不能假定是 ap1。
function guest_netdevs(ssid) {
	let out = [], cur = null;
	let data = cmd_output("iw dev 2>/dev/null");
	for (let line in split(data, "\n")) {
		let mi = match(line, /^\s*Interface ([^ \t]+)/);
		if (mi) { cur = mi[1]; continue; }
		if (cur == null) continue;
		let ms = match(line, /^\s*ssid (.+)$/);
		if (ms && trim(ms[1]) == ssid) push(out, cur);
	}
	return out;
}

// 把访客 SSID/密码/开关写入本机 wireless；时段外保持 disabled
function guest_write_wireless(cfg) {
	let open = guest_open_now(cfg);
	let wc = uci.cursor();
	wc.load("wireless");
	let keep = {};
	let radios = [];
	wc.foreach("wireless", "wifi-device", function(d) {
		push(radios, d[".name"]);
	});
	for (let rname in radios) {
		let sid = GUEST_SEC_PREFIX + rname;
		keep[sid] = true;
		if (wc.get("wireless", sid) == null)
			wc.set("wireless", sid, "wifi-iface");
		wc.set("wireless", sid, "device", rname);
		wc.set("wireless", sid, "mode", "ap");
		wc.set("wireless", sid, "ssid", cfg.ssid != "" ? cfg.ssid : GUEST_DEFAULT_SSID);
		if (cfg.key != "") {
			wc.set("wireless", sid, "encryption", "psk2");
			wc.set("wireless", sid, "key", cfg.key);
		} else {
			wc.set("wireless", sid, "encryption", "none");
			wc.delete("wireless", sid, "key");
		}
		wc.set("wireless", sid, "network", GUEST_IFACE);
		wc.set("wireless", sid, "wifiroam_guest", "1");
		wc.set("wireless", sid, "disabled", (cfg.enabled && open) ? "0" : "1");
	}
	let stale = [];
	wc.foreach("wireless", "wifi-iface", function(s) {
		if (s.wifiroam_guest != "1") return;
		if (!keep[s[".name"]]) push(stale, s[".name"]);
	});
	for (let sid in stale) wc.delete("wireless", sid);
	wc.commit("wireless");
	return open;
}

// 关闭访客网络时删除残留的桥/接口/DHCP/防火墙段（nft 与 tc 由 after_reload 清理）
function guest_remove_infra() {
	let nc = uci.cursor();
	nc.load("network");
	nc.delete("network", GUEST_IFACE);
	nc.delete("network", GUEST_DEV);
	nc.commit("network");

	let dc = uci.cursor();
	dc.load("dhcp");
	dc.delete("dhcp", GUEST_IFACE);
	dc.commit("dhcp");

	let fc = uci.cursor();
	fc.load("firewall");
	fc.foreach("firewall", "zone", function(z) {
		if (z.name == "guest" && z.network == GUEST_IFACE)
			fc.delete("firewall", z[".name"]);
	});
	fc.delete("firewall", GUEST_ZONE);
	for (let r in [ "wifiroam_guest_dhcp", "wifiroam_guest_dns_u", "wifiroam_guest_dns_t",
	                GUEST_FWD_WAN, GUEST_FWD_LAN, GUEST_SNAT ])
		fc.delete("firewall", r);
	fc.commit("firewall");
}

// 访客桥 / 接口 / DHCP / 防火墙。桥本身固定 br-guest，端口由 guest_port_sync 填。
function guest_write_infra(cfg) {
	let nc = uci.cursor();
	nc.load("network");
	if (nc.get("network", GUEST_DEV) == null)
		nc.set("network", GUEST_DEV, "device");
	nc.set("network", GUEST_DEV, "type", "bridge");
	nc.set("network", GUEST_DEV, "name", GUEST_BRIDGE);
	if (nc.get("network", GUEST_IFACE) == null)
		nc.set("network", GUEST_IFACE, "interface");
	nc.set("network", GUEST_IFACE, "proto", "static");
	nc.set("network", GUEST_IFACE, "device", GUEST_BRIDGE);
	nc.set("network", GUEST_IFACE, "ipaddr", GUEST_IP);
	nc.set("network", GUEST_IFACE, "netmask", "255.255.255.0");
	nc.commit("network");

	let dc = uci.cursor();
	dc.load("dhcp");
	if (dc.get("dhcp", GUEST_IFACE) == null)
		dc.set("dhcp", GUEST_IFACE, "dhcp");
	dc.set("dhcp", GUEST_IFACE, "interface", GUEST_IFACE);
	dc.set("dhcp", GUEST_IFACE, "start", "10");
	dc.set("dhcp", GUEST_IFACE, "limit", "100");
	dc.set("dhcp", GUEST_IFACE, "leasetime", "12h");
	/* 本机 dnsmasq 的 dhcpv4/dhcpv6 默认值是 disabled，不显式置 server 就不出 dhcp-range。
	   访客只有 IPv4，DHCPv6/RA 全部关闭。force 跳过 br-guest 上的 udhcpc 探测。 */
	dc.set("dhcp", GUEST_IFACE, "dhcpv4", "server");
	dc.set("dhcp", GUEST_IFACE, "dhcpv6", "disabled");
	dc.set("dhcp", GUEST_IFACE, "force", "1");
	dc.commit("dhcp");

	let fc = uci.cursor();
	fc.load("firewall");
	let zsec = null;
	fc.foreach("firewall", "zone", function(z) {
		if (z.name == "guest" && zsec == null) zsec = z[".name"];
	});
	if (zsec == null) { zsec = GUEST_ZONE; fc.set("firewall", zsec, "zone"); }
	fc.set("firewall", zsec, "name", "guest");
	/* 访客区只用 device 定义，不能写 network / subnet：
	   1) 写 network 时 fw4 会把访客物理设备（br-guest / phy*-ap1）自动加进
	      flowtable，流量被（硬件）卸载后绕过 qdisc，限速失效；
	   2) 写 subnet 时 fw4 会给 input 链加 "ip saddr 172.16.10.0/24" 条件，
	      DHCPDISCOVER 的源地址是 0.0.0.0，匹配不上就进不了 input_guest，
	      DHCP 放行规则不生效，访客拿不到 IP。
	   只写 device 时 related_physdevs / related_subnets 都为空，不会进
	   flowtable、也不带 saddr；NAT 由 srcnat_wan 的全局 masq 处理。 */
	fc.delete("firewall", zsec, "network");
	fc.delete("firewall", zsec, "subnet");
	fc.set("firewall", zsec, "device", GUEST_BRIDGE);
	fc.set("firewall", zsec, "input", "REJECT");
	fc.set("firewall", zsec, "output", "ACCEPT");
	fc.set("firewall", zsec, "forward", "REJECT");

	// input 默认 REJECT，只放行访客自己需要的 DHCP 与 DNS
	let rules = [
		{ sec: "wifiroam_guest_dhcp",    proto: "udp", port: "67" },
		{ sec: "wifiroam_guest_dns_u",   proto: "udp", port: "53" },
		{ sec: "wifiroam_guest_dns_t",   proto: "tcp", port: "53" },
	];
	for (let r in rules) {
		if (fc.get("firewall", r.sec) == null) fc.set("firewall", r.sec, "rule");
		fc.set("firewall", r.sec, "name", r.sec);
		fc.set("firewall", r.sec, "src", "guest");
		fc.set("firewall", r.sec, "proto", r.proto);
		fc.set("firewall", r.sec, "dest_port", r.port);
		fc.set("firewall", r.sec, "target", "ACCEPT");
		fc.set("firewall", r.sec, "family", "ipv4");
		fc.set("firewall", r.sec, "enabled", "1");
	}

	let is_sap = state.cfg.role == "sap";
	/* 主AP 走 wan 出口；子AP 是二层桥接 AP，没有自己的 wan，改由
	   guest→lan 转发 + SNAT。不用的 forwarding 直接删除，避免 fw4 每次
	   reload 报「section is disabled」 */
	if (!is_sap) {
		if (fc.get("firewall", GUEST_FWD_WAN) == null)
			fc.set("firewall", GUEST_FWD_WAN, "forwarding");
		fc.set("firewall", GUEST_FWD_WAN, "src", "guest");
		fc.set("firewall", GUEST_FWD_WAN, "dest", "wan");
		fc.set("firewall", GUEST_FWD_WAN, "enabled", "1");
	} else {
		fc.delete("firewall", GUEST_FWD_WAN);
	}

	if (is_sap || cfg.allow_lan) {
		if (fc.get("firewall", GUEST_FWD_LAN) == null)
			fc.set("firewall", GUEST_FWD_LAN, "forwarding");
		fc.set("firewall", GUEST_FWD_LAN, "src", "guest");
		fc.set("firewall", GUEST_FWD_LAN, "dest", "lan");
		fc.set("firewall", GUEST_FWD_LAN, "enabled", "1");
	} else {
		fc.delete("firewall", GUEST_FWD_LAN);
	}

	// 子AP 的“外网”其实走 lan 桥到主AP，必须放行 guest→lan 并做 SNAT，
	// 否则主AP 没有访客子网的回程路由。
	// 不能用 uci 的 nat 段：fw4 按出接口归 zone，src=guest 的规则只会出现在
	// "oifname br-guest" 的 srcnat_guest 链里，反而会把去访客的下行包 SNAT 掉。
	// SNAT 改由 guest_nft_apply 写在自建表（oifname 为 lan 侧）。
	fc.delete("firewall", GUEST_SNAT);
	fc.commit("firewall");
}

// 独立 nft 表做访客→内网的兜底拦截（fw4 的 accept 规则之前生效）。
// 允许访客访问内网资源时整表删除。
// 注意：本机 nft 的 -f 文件模式不能解析 table/chain 声明，必须先建表与链。
function guest_nft_apply(cfg) {
	let info = guest_lan_info();
	let snat_ip = info.ip != "" ? info.ip : state.self.ip;
	let sig = (cfg.enabled ? "1" : "0") + "|" + (cfg.allow_lan ? "1" : "0") + "|" +
	          (state.cfg.role ?? "") + "|" + snat_ip + "|" + info.cidr;
	if (sig == state._guest_nft_sig) return;
	state._guest_nft_sig = sig;

	cmd_output(sprintf("nft delete table inet %s 2>/dev/null", GUEST_NFT_TABLE));
	if (!cfg.enabled) return;
	cmd_output(sprintf("nft add table inet %s 2>/dev/null", GUEST_NFT_TABLE));

	/* 子AP 没有独立 wan：访客流量经 br-lan 送主AP，必须在本机 SNAT 成 lan
	   地址，主AP 才能把回包按访客子网送回。fw4 的 nat 段按出接口归 zone，
	   覆盖不到这个方向，所以放在自建表里做。 */
	if (state.cfg.role == "sap" && snat_ip != "") {
		cmd_output(sprintf(
			"nft add chain inet %s nat '{ type nat hook postrouting priority srcnat; policy accept; }' 2>/dev/null",
			GUEST_NFT_TABLE));
		cmd_output(sprintf("nft add rule inet %s nat ip saddr %s oifname %s snat ip to %s 2>/dev/null",
			GUEST_NFT_TABLE, GUEST_NET, state.brdev, snat_ip));
	}

	if (cfg.allow_lan) return;
	/* 链名不能用 fwd：nft 把 fwd 当保留字，会报 unexpected fwd */
	cmd_output(sprintf(
		"nft add chain inet %s guard '{ type filter hook forward priority -20; policy accept; }' 2>/dev/null",
		GUEST_NFT_TABLE));
	cmd_output(sprintf("nft add rule inet %s guard iifname %s ip daddr %s drop 2>/dev/null",
		GUEST_NFT_TABLE, GUEST_BRIDGE, info.cidr));
	/* IPv6 也要兜底：访客网络没有下发 IPv6 地址（无 RA / DHCPv6），但终端
	   可以手工配置一个与内网同前缀的地址，只拦 IPv4 时它仍能从 lan 侧进内网。 */
	cmd_output(sprintf(
		"nft add rule inet %s guard iifname %s oifname %s meta l3proto ipv6 drop 2>/dev/null",
		GUEST_NFT_TABLE, GUEST_BRIDGE, state.brdev));
}

function guest_client_ips() {
	let out = [], seen = {};
	let netprefix = split(GUEST_NET, "/")[0];
	netprefix = substr(netprefix, 0, length(netprefix) - length(split(netprefix, ".")[3]) - 1) + ".";
	let data = fs.readfile("/tmp/dhcp.leases") ?? "";
	for (let line in split(data, "\n")) {
		let f = split(trim(line), " ");
		if (length(f) < 4) continue;
		let ip = f[2];
		if (index(ip, netprefix) != 0 || ip == GUEST_IP || seen[ip]) continue;
		seen[ip] = true; push(out, ip);
	}
	let neigh = cmd_output("ip neigh show dev " + GUEST_BRIDGE + " 2>/dev/null");
	for (let line in split(neigh, "\n")) {
		let m = match(line, /^([0-9.]+)\s/);
		if (!m) continue;
		let ip = m[1];
		if (index(ip, netprefix) != 0 || ip == GUEST_IP || seen[ip]) continue;
		seen[ip] = true; push(out, ip);
	}
	return out;
}

// 清理已不需要 qdisc 的访客 netdev；桥上的旧 qdisc 一并删除（历史版本挂在桥上）
function guest_tc_cleanup(keep) {
	for (let d in state.guest_tc_devs) {
		if (keep != null && index(keep, d) >= 0) continue;
		cmd_output("tc qdisc del dev " + d + " root 2>/dev/null");
	}
	cmd_output("tc qdisc del dev " + GUEST_BRIDGE + " root 2>/dev/null");
	state.guest_tc_devs = keep ?? [];
}

// 每台访客设备下行限速：qdisc 必须挂在具体的访客 netdev 上。
// 挂在 br-guest 上的方案实测无效——桥转发（br_dev_xmit）发出的报文不经过
// 桥设备自身的根 qdisc，桥端口才是真正的出队点，所以限制完全不生效。
function guest_tc_apply(cfg) {
	let bw = cfg.bandwidth ?? 0;
	let ports = (cfg.enabled && bw > 0) ? guest_netdevs(cfg.ssid) : [];

	if (length(ports) == 0) {
		// 关闭/时段外/无线还没起来：清掉旧规则，等下一轮再建
		if (length(state.guest_tc_devs) > 0 ||
		    match(cmd_output("tc qdisc show dev " + GUEST_BRIDGE + " 2>/dev/null"), /htb/)) {
			state.guest_tc_sig = "";
			guest_tc_cleanup([]);
		}
		return;
	}

	let ips = guest_client_ips();
	let sig = "" + bw;
	for (let p in ports) sig += "|d" + p;
	for (let ip in ips) sig += "|" + ip;

	let have = true;
	for (let p in ports) {
		if (index(cmd_output("tc qdisc show dev " + p + " 2>/dev/null"), "htb") < 0) {
			have = false;
			break;
		}
	}
	if (sig == state.guest_tc_sig && have) return;
	state.guest_tc_sig = sig;
	guest_tc_cleanup(ports);

	for (let p in ports) {
		cmd_output(sprintf("tc qdisc add dev %s root handle 1: htb default 20 2>/dev/null", p));
		// 默认类同样按限速值：拿不到终端 IP（静态 IP、租约未落盘、刚入网）时
		// 流量会落到这里，若仍给 2Gbit 就等于完全不限
		cmd_output(sprintf("tc class add dev %s parent 1: classid 1:20 htb rate %dkbit ceil %dkbit 2>/dev/null",
			p, bw * 1000, bw * 1000));
		let i = 20;
		for (let ip in ips) {
			i++;
			let cid = "1:" + i;
			cmd_output(sprintf("tc class add dev %s parent 1: classid %s htb rate %dkbit ceil %dkbit 2>/dev/null",
				p, cid, bw * 1000, bw * 1000));
			cmd_output(sprintf("tc filter add dev %s parent 1: protocol ip prio 1 u32 match ip dst %s/32 flowid %s 2>/dev/null",
				p, ip, cid));
		}
	}
}

// 无线重启后 netdev 才会出现，先按 SSID 找到接口再挂到 br-guest
guest_port_sync = function(cfg, cb, tries) {
	tries = tries ?? 0;
	let open = guest_open_now(cfg);
	if (!cfg.enabled) {
		let nc = uci.cursor();
		nc.load("network");
		nc.delete("network", GUEST_DEV);
		nc.commit("network");
		if (cb) cb();
		return;
	}
	let ports = (cfg.enabled && open) ? guest_netdevs(cfg.ssid) : [];
	if (length(ports) == 0 && cfg.enabled && open && tries < 10) {
		uloop.timer(1000, function() { guest_port_sync(cfg, cb, tries + 1); });
		return;
	}
	let nc = uci.cursor();
	nc.load("network");
	if (nc.get("network", GUEST_DEV) == null)
		nc.set("network", GUEST_DEV, "device");
	nc.set("network", GUEST_DEV, "type", "bridge");
	nc.set("network", GUEST_DEV, "name", GUEST_BRIDGE);
	if (length(ports) > 0)
		nc.set("network", GUEST_DEV, "ports", ports);
	else
		nc.delete("network", GUEST_DEV, "ports");
	nc.commit("network");
	if (cb) cb();
};

guest_after_reload = function(cfg) {
	uloop.process("/etc/init.d/dnsmasq", [ "reload" ], null,
		function() {});
	uloop.process("/etc/init.d/firewall", [ "reload" ], null, function() {
		guest_nft_apply(cfg);
		state.guest_tc_sig = "";
		guest_tc_apply(cfg);
	});
};

// 本机落地：写 wireless / network / dhcp / firewall，再异步重启无线并补齐桥端口
apply_guest_local = function(cfg) {
	state.guest_open = guest_open_now(cfg);
	guest_write_wireless(cfg);
	if (cfg.enabled)
		guest_write_infra(cfg);
	else
		guest_remove_infra();

	uloop.process("/etc/init.d/network", [ "reload" ], null, function() {});
	uloop.process("/sbin/wifi", [ "reload" ], null, function(res) {
		log("guest wifi reload rc=" + res);
		guest_port_sync(cfg, function() {
			uloop.process("/etc/init.d/network", [ "reload" ], null, function() {
				guest_after_reload(cfg);
			});
		}, 0);
	});
	return { ok: true };
};

// 校验并写入本机 wifiroam.guest（主AP/子AP 都走这里）
guest_save_local = function(g) {
	let enabled = g.enabled ? true : false;
	let ssid = trim(g.ssid ?? "");
	let key = g.open ? "" : (g.key ?? "");
	let start = trim(g.start ?? "08:00");
	let end = trim(g.end ?? "23:00");
	if (enabled && (length(ssid) < 1 || length(ssid) > 32)) return false;
	if (key != "" && (length(key) < 8 || length(key) > 64)) return false;
	if (hhmm_minutes(start) == null || hhmm_minutes(end) == null) return false;

	let cur = uci.cursor();
	cur.load("wifiroam");
	if (cur.get("wifiroam", GUEST_SECTION) == null)
		cur.set("wifiroam", GUEST_SECTION, "guest");
	cur.set("wifiroam", GUEST_SECTION, "enabled", enabled ? "1" : "0");
	cur.set("wifiroam", GUEST_SECTION, "ssid",
		ssid != "" ? ssid : GUEST_DEFAULT_SSID);
	cur.set("wifiroam", GUEST_SECTION, "key", key);
	cur.set("wifiroam", GUEST_SECTION, "bandwidth", "" + int(g.bandwidth ?? 0));
	cur.set("wifiroam", GUEST_SECTION, "schedule", g.schedule ? "1" : "0");
	cur.set("wifiroam", GUEST_SECTION, "start", start);
	cur.set("wifiroam", GUEST_SECTION, "end", end);
	cur.set("wifiroam", GUEST_SECTION, "allow_lan", g.allow_lan ? "1" : "0");
	cur.set("wifiroam", GUEST_SECTION, "config_ver", "" + int(g.ver ?? 0));
	cur.commit("wifiroam");
	return true;
};

// 定时检查开放时段；只在跨过边界时重启无线。限速规则每轮同步一次
guest_tick = function() {
	if (state.cfg.role == "unconfigured") return;
	let g = guest_cfg();
	if (!g.enabled) {
		state.guest_open = false;
		state.guest_tc_sig = "";
		guest_nft_apply(g);
		return;
	}
	/* 旧版本访客区用 option network / subnet 定义（会让 vif 进 flowtable、
	   并给 DHCP 加上 saddr 限制），子AP 还留着无效的 uci nat 段；
	   进程升级后做一次性迁移 */
	if (state._guest_zone_migrated != true) {
		let mc = uci.cursor();
		mc.load("firewall");
		state._guest_zone_migrated = true;
		if (mc.get("firewall", GUEST_ZONE, "network") != null ||
		    mc.get("firewall", GUEST_ZONE, "subnet") != null ||
		    (state.cfg.role == "sap" && mc.get("firewall", GUEST_SNAT) != null)) {
			guest_write_infra(g);
			cmd_output("/etc/init.d/firewall reload 2>/dev/null");
			state._guest_nft_sig = "";
		}
	}
	/* 进程重启后内核里的 nft 表可能丢失（设备重启），按需补建/清理 */
	guest_nft_apply(g);
	// 防火墙 stop/restart 会清空整张规则集：表没了就清签名重建，
	// 否则子 AP 访客的 SNAT 规则丢失，访客会一直上不了网
	if (g.enabled && nft_table_lost(GUEST_NFT_TABLE)) {
		state._guest_nft_sig = "";
		guest_nft_apply(g);
	}
	let open = guest_open_now(g);
	if (state.guest_open == null) { state.guest_open = open; return; }
	if (open == state.guest_open) { guest_tc_apply(g); return; }
	state.guest_open = open;

	let wc = uci.cursor();
	wc.load("wireless");
	wc.foreach("wireless", "wifi-iface", function(s) {
		if (s.wifiroam_guest != "1") return;
		wc.set("wireless", s[".name"], "disabled", open ? "0" : "1");
	});
	wc.commit("wireless");
	push_event("guest_schedule", "", open ? "open" : "closed");
	uloop.process("/sbin/wifi", [ "reload" ], null, function() {
		guest_port_sync(g, function() {
			uloop.process("/etc/init.d/network", [ "reload" ], null, function() {
				guest_after_reload(g);
			});
		}, 0);
	});
};

// ------------------------------------------------------- client collection
function freq_band(f) {
	if (!f) return null;
	if (f < 3000) return "2g";
	if (f < 5900) return "5g";
	return "6g";
}

function parse_leases() {
	let out = {};
	let data = fs.readfile("/tmp/dhcp.leases");
	if (!data) return out;
	for (let line in split(data, "\n")) {
		let f = split(trim(line), " ");
		if (length(f) < 4) continue;
		let mn = macnorm(f[1]);
		if (length(mn) != 12) continue;
		out[mn] = {
			ip: f[2], hostname: f[3] != "*" ? f[3] : null,
			expires: int(f[0]) ?? 0,
			clientid: length(f) >= 5 && f[4] != "*" ? f[4] : null,
		};
	}
	return out;
}

function parse_neigh_scan() {
	let out = {};
	let data = cmd_output(`ip neigh show dev ${state.brdev} 2>/dev/null`);
	for (let line in split(data, "\n")) {
		let f = split(trim(line), " ");
		if (length(f) < 3) continue;
		let ip = f[0];
		let mac = field_after(f, "lladdr");
		let st = f[length(f) - 1];
		if (!mac || index(ip, ":") >= 0) continue;      // ipv4 only
		if (st == "FAILED" || st == "INCOMPLETE") continue;
		out[macnorm(mac)] = { ip };
	}
	return out;
}

// 同一轮 tick 里 build_topology / devlist_live / find_client 会各自再取一次
// 邻居表，每次都是 fork 一个 ip 进程。1s 内复用同一次结果。
function parse_neigh() {
	let now = time();
	let c = state._neigh_cache;
	if (c && now - c.ts <= 1) return c.map;
	let map = parse_neigh_scan();
	state._neigh_cache = { ts: now, map };
	return map;
}

// CAP 下发的终端名称表：SAP 上没有 DHCP 服务，/tmp/dhcp.leases 为空，
// 只能由 CAP 把租约里的主机名/IP 同步过来，子 AP 拓扑才能显示名称
function client_names() {
	let out = {};
	for (let mn, n in parse_neigh())
		out[mn] = { ip: n.ip };
	for (let mn, l in parse_leases())
		out[mn] = { hostname: l.hostname, ip: l.ip };
	return out;
}

// 桥端口号 → 接口名。brctl showmacs 的端口列是桥内部编号，必须映射回
// 网卡名才能判断是不是有线口。不同固件的 brctl showstp 格式不一致（有的
// 干脆没装 brctl），所以优先读内核在 sysfs 暴露的 brport/port_no。
function bridge_port_names() {
	let map = {};
	let dir = "/sys/class/net/" + state.brdev + "/brif";
	for (let p in fs.glob(dir + "/*")) {
		let parts = split(p, "/");
		let name = parts[length(parts) - 1] ?? "";
		if (name == "") continue;
		let no = trim(fs.readfile(sprintf("%s/%s/brport/port_no", dir, name)) ?? "");
		if (match(no, /^[0-9]+$/) != null) map[no] = name;
	}
	if (length(keys(map)) > 0) return map;
	// 老内核没有 brport/port_no 时退回 brctl，两种输出顺序都兼容：
	// "phy0-sta0 (7)" 与 "7 (phy0-sta0)"
	// 注意：方括号里的 \s 在 ucode 里是字面量 's'（POSIX 括号内不做转义），
	// 用 [^\s] 会漏掉 phy0-sta0 这类含 s 的口名，必须写 [^ \t]。
	let data = cmd_output(`brctl showstp ${state.brdev} 2>/dev/null`);
	for (let line in split(data, "\n")) {
		let m = match(line, /^([^ \t]+) \(([0-9]+)\)/);
		if (m) { map[m[2]] = m[1]; continue; }
		m = match(line, /^([0-9]+) \(([^ \t]+)\)/);
		if (m) map[m[1]] = m[2];
	}
	return map;
}

function parse_fdb() {
	let out = {};
	let data = cmd_output(`bridge fdb show br ${state.brdev} 2>/dev/null`);
	if (data != "") {
		for (let line in split(data, "\n")) {
			let f = split(trim(line), " ");
			if (length(f) < 3) continue;
			let mn = macnorm(f[0]);
			if (length(mn) != 12) continue;
			if (index(f, "self") >= 0 || index(f, "permanent") >= 0) continue;
			let port = field_after(f, "dev");
			if (!port) continue;
			out[mn] = port;
		}
		return out;
	}

	let pnames = bridge_port_names();
	data = cmd_output(`brctl showmacs ${state.brdev} 2>/dev/null`);
	// brctl 的列分隔符是 TAB（且年龄列前有额外空格），必须按任意空白分割
	for (let line in split(data, "\n")) {
		let f = split(trim(line), /[ \t]+/);
		if (length(f) < 3) continue;
		let mn = macnorm(f[1]);
		if (length(mn) != 12) continue;
		if (f[2] == "yes") continue;   // 网桥自身接口 MAC
		out[mn] = pnames[f[0]] ?? f[0];
	}
	return out;
}

// 各站点的累计字节数（iw station dump）：用于由两次采样差分出实时上下行速率。
// hostapd 的 get_clients 只给信号/协商速率，没有字节计数，故单独取一次。
function station_bytes(ifname) {
	let now = time();
	let cache = state.bytes_cache[ifname];
	if (cache && now - cache.ts <= 1) return cache.map;

	let out = {};
	let data = cmd_output(`iw dev ${ifname} station dump 2>/dev/null`);
	let mac = null, rx = 0, tx = 0;

	for (let line in split(data, "\n")) {
		let t = trim(line);
		if (substr(t, 0, 8) == "Station ") {
			if (mac) out[mac] = { rx, tx };
			mac = macnorm(substr(t, 8, 17));
			rx = 0; tx = 0;
		}
		else if (mac && substr(t, 0, 9) == "rx bytes:") {
			rx = int(trim(substr(t, 9))) ?? 0;
		}
		else if (mac && substr(t, 0, 9) == "tx bytes:") {
			tx = int(trim(substr(t, 9))) ?? 0;
		}
	}
	if (mac) out[mac] = { rx, tx };

	state.bytes_cache[ifname] = { ts: now, map: out };
	return out;
}

function local_clients_scan(now) {
	let clients = {};

	// AP 自身接口 MAC（含无线回程 STA 口）不是终端：对端 AP 用无线回程接入时，
	// 其 STA 口会在本机 hostapd 客户端表里出现，若不排除会与 AP 节点重复计数
	let excl = {};
	for (let m in keys(state.self.ifaces ?? {})) excl[m] = true;
	for (let pmn, p in state.peers)
		for (let m in keys(p.info?.ifaces ?? {})) excl[m] = true;

	// wireless stations via hostapd ubus
	let ifmap = {};
	let ws = ubusc.call("network.wireless", "status");
	for (let rname, r in ws ?? {}) {
		let band = r.config?.band;
		for (let ifc in r.interfaces ?? []) {
			if (ifc.ifname)
				ifmap[ifc.ifname] = { ssid: ifc.config?.ssid, band };
		}
	}
	// hostapd ubus 对象名为 hostapd.<ifname>；ubus list(pattern) 在本平台
	// 返回签名表而非名称，故按 ifname 直接拼装
	// 隐藏回程 AP 上的站点都是成员 AP 的上联 STA，不是终端；不跳过就会在
	// 拓扑/终端列表里多出一台「没有 IP 的无线终端」，并与 AP 节点重复。
	// 这里按接口整体排除，比等 hello 里的 ifaces 到达更及时。
	let bh_ap = backhaul_ifname();
	for (let ifname in keys(ifmap)) {
		if (ifname == bh_ap) continue;
		let res = ubusc.call("hostapd." + ifname, "get_clients");
		if (!res?.clients) continue;
		let bytes = station_bytes(ifname);
		for (let mac, ci in res.clients) {
			let mn = macnorm(mac);
			if (excl[mn]) continue;   // AP 自身接口，不是终端
			clients[mn] = {
				mac: uc(mac), type: "wifi", ifname,
				ssid: ifmap[ifname]?.ssid,
				band: ifmap[ifname]?.band ?? freq_band(res.freq),
				rssi: ci.signal ?? null,
				connected_time: ci.connected_time ?? null,
				// hostapd 上报的 rate 单位是 100 kbit/s（驱动速率 ×100），
				// 除以 100000 换算为 Mbps（如 7220000 -> 72.2 Mbps）；
				// 注意 ucode 整数相除会截断，必须用浮点字面量
				tx_rate: ci.rate?.tx != null ? ci.rate.tx / 100000.0 : null,
				rx_rate: ci.rate?.rx != null ? ci.rate.rx / 100000.0 : null,
				// 实时速率（Mbps）：由站点字节计数两次采样差分得到。
				// rx_speed = 终端 → AP（终端发送），tx_speed = AP → 终端（终端接收）
				rx_speed: null, tx_speed: null,
			};

			let b = bytes[mn];
			if (!b) continue;

			let prev = state.client_bytes[mn];
			if (prev && now > prev.ts) {
				let dt = now - prev.ts;
				// 计数回退（终端重连/计数器复位）时本轮不出速率。
				// 关键：ucode 整数相除会截断（全 int 运算时 <1Mbps 的速率
				// 全被截成 0），必须用浮点字面量 8.0 提升精度
				if (b.rx >= prev.rx)
					clients[mn].rx_speed = (b.rx - prev.rx) * 8.0 / dt / 1000000;
				if (b.tx >= prev.tx)
					clients[mn].tx_speed = (b.tx - prev.tx) * 8.0 / dt / 1000000;
			}
			state.client_bytes[mn] = { ts: now, rx: b.rx, tx: b.tx };
		}
	}

	// ip/hostname enrichment + wired clients
	let leases = parse_leases();
	let neigh = parse_neigh();
	let fdb = parse_fdb();

	for (let mn, l in leases) {
		if (clients[mn]) {
			clients[mn].ip = l.ip;
			clients[mn].hostname = l.hostname;
		}
	}
	for (let mn, n in neigh) {
		if (clients[mn] && !clients[mn].ip) clients[mn].ip = n.ip;
	}
	// SAP：用 CAP 下发的名称表补全主机名/IP（本机无 DHCP 租约）
	for (let mn, n in state.net_names ?? {}) {
		if (!clients[mn]) continue;
		if (clients[mn].hostname == null && n.hostname != null)
			clients[mn].hostname = n.hostname;
		if (clients[mn].ip == null && n.ip != null)
			clients[mn].ip = n.ip;
	}

	let self_mn = macnorm(state.self.mac);

	// 级联/上行口：其他 AP（peers/discovered）的 MAC 在 FDB 中所处的端口，
	// 其下游终端由对端 AP 自行上报，本机不再计为终端
	// （否则对端 WiFi 终端会被本机 FDB 从上行口学成 wired 幻影，漫游后长期挂在旧 AP 下）
	let cascade = {};
	for (let mn, p in state.peers) {
		let pt = fdb[mn];
		if (pt) cascade[pt] = true;
		// 无线回程/桥接的 SAP 可能只暴露其 STA/AP 接口 MAC，
		// 这些 MAC 所在的网桥端口同样是"通往对端 AP"的级联口
		for (let m in keys(p.info?.ifaces ?? {})) {
			let q = fdb[m];
			if (q) cascade[q] = true;
		}
	}
	for (let mn in keys(state.discovered)) {
		let pt = fdb[mn];
		if (pt) cascade[pt] = true;
	}

	// 有线终端在线依据只用 FDB（帧级存活，~5min 老化）：
	// DHCP lease（12h）与 ARP STALE 长期残留，会把已离线设备算进来；
	// wired_seen 提供 WIRED_TTL 滞后，防止 FDB 老化边缘抖动
	let seen = state.wired_seen;
	for (let mn, port in fdb) {
		if (mn == self_mn) continue;
		if (excl[mn]) { delete seen[mn]; continue; }      // AP 自身接口
		if (substr(mn, 0, 6) == "01005e" || substr(mn, 0, 4) == "3333") continue;
		if (substr(mn, 0, 6) == "0180c2") continue;       // L2 控制帧（STP/LLDP 等）
		// AP 节点或级联口下游：立即从有线表清除，避免重启初期对端尚未
		// 上报时被记成有线终端后残留 WIRED_TTL 那么久
		if (state.peers[mn] || state.discovered[mn]) { delete seen[mn]; continue; }
		if (cascade[port]) { delete seen[mn]; continue; } // 对端 AP 下游
		seen[mn] = now;
	}
	for (let mn in keys(seen)) {
		if (now - seen[mn] > WIRED_TTL) {
			delete seen[mn];
			continue;
		}
		if (clients[mn]) continue;                        // already wifi
		clients[mn] = {
			mac: maccolon(mn), type: "wired",
			ip: leases[mn]?.ip ?? neigh[mn]?.ip ?? state.net_names?.[mn]?.ip ?? null,
			hostname: leases[mn]?.hostname ?? state.net_names?.[mn]?.hostname ?? null,
			port: fdb[mn] ?? null,
		};
	}

	// first-seen tracking
	for (let mn in keys(clients)) {
		if (!state.client_seen[mn]) state.client_seen[mn] = now;
		clients[mn].since = state.client_seen[mn];
	}
	return clients;
}

// local_clients() 的一次完整扫描要跑 2+N 次 ubus 调用并 fork 3~5 个外部
// 命令（iw / ip neigh / bridge fdb）。同一个 10s tick 里，终端历史、设备
// 分组刷新、定时断网、固定 AP、主路由的进出事件以及页面轮询都会各扫一遍，
// 在单核路由器上大部分是重复劳动。这里加一层 1s 复用：同一时刻的多次调用
// 共享一次扫描（与 bytes_cache 的 1s 窗口一致）。
// 返回的是顶层表的浅拷贝：调用方往表里增删条目不会污染缓存，各调用方对
// ip/hostname 的补全仍会体现在同一份终端对象上。
function local_clients() {
	let now = time();
	let c = state._clients_cache;
	if (!c || now - c.ts > 1) {
		c = { ts: now, map: local_clients_scan(now) };
		state._clients_cache = c;
	}
	let map = {};
	for (let mn, cl in c.map) map[mn] = cl;
	return map;
}

function diff_events(prev, cur, apname) {
	for (let mn in keys(cur))
		if (!prev[mn]) push_event("client_join", maccolon(mn), apname, client_name_of(mn, cur));
	for (let mn in keys(prev))
		if (!cur[mn]) push_event("client_leave", maccolon(mn), apname, client_name_of(mn, prev));
}

// ------------------------------------------------------------- UDP discovery
function udp_send(obj) {
	if (!udp_sock) return;
	let data = sprintf("%.J", obj);
	// 同时发 LAN 定向广播和受限广播：新设备可能以 WAN 口接在主路由
	// 所在的网段（自身 LAN 是 192.168.1.1 等其它地址），只发本机 LAN
	// 广播时主路由收不到；受限广播会走默认路由（通常是 WAN）。
	let targets = {};
	if (state.bcast) targets[state.bcast] = true;
	targets["255.255.255.255"] = true;
	for (let dst in targets)
		udp_sock.send(data, 0, { address: dst, port: UDP_PORT });
}

function send_hello() {
	udp_send({
		magic: MAGIC, ver: 1, role: state.cfg.role,
		mac: state.self.mac, ip: state.self.ip,
		name: state.self.name, model: state.self.model,
		nonce: state.self.nonce,
		thash: substr(sha256("wifiroam:" + state.cfg.token), 0, 16),
		alias_ver: state.aliases.ver, ts: time(),
	});
}

// 已组网成员（含本机）占用的全部接口 MAC。配对后子 AP 切到中继 AP 模式时
// br-lan 的 MAC 可能变化，发现表里会留下旧 MAC 的条目；只按当前 peer 的
// 单个 MAC 比对时，界面就会再次把已经添加过的子路由当成新设备。
function member_mac_set() {
	let out = {};
	let self_mn = macnorm(state.self.mac);
	if (length(self_mn) == 12) out[self_mn] = true;
	for (let m in keys(state.self.ifaces ?? {})) out[m] = true;
	for (let mn, p in state.peers) {
		out[mn] = true;
		let pm = macnorm(p.mac ?? "");
		if (length(pm) == 12) out[pm] = true;
		for (let m in keys(p.info?.ifaces ?? {})) out[m] = true;
	}
	return out;
}

function udp_rx() {
	while (true) {
		let peer = {};
		let data = udp_sock.recv(4096, 0, peer);
		if (!data) break;
		let msg;
		try { msg = json(data); } catch (e) { continue; }
		if (type(msg) != "object" || msg.magic != MAGIC) continue;
		let mn = macnorm(msg.mac);
		if (length(mn) != 12 || mn == macnorm(state.self.mac)) continue;

		// 主路由定向通知本子路由退出组网（重置角色 / 删除该子路由时发送）
		if (msg.type == "leave") {
			let tgt = macnorm(msg.target ?? "");
			if (state.cfg.role == "sap" && tgt == macnorm(state.self.mac) &&
			    (state.link?.cap_mac == mn ||
			     (state.cfg.cap_ip != "" && msg.ip == state.cfg.cap_ip))) {
				log("leave frame from CAP (udp)");
				uloop.timer(100, sap_leave_network);
			}
			continue;
		}

		if (msg.role == "unconfigured") {
			// 已组网成员（或它配对前用过的旧接口 MAC）不再算「新设备」
			if (member_mac_set()[mn]) continue;
			// 主AP 被重置后会重新广播为 unconfigured：已组网的子AP
			// 跟随退出，即使 leave 帧丢失也能回到未组网状态
			if (state.cfg.role == "sap" &&
			    (state.link?.cap_mac == mn ||
			     (state.cfg.cap_ip != "" && msg.ip == state.cfg.cap_ip)))
				uloop.timer(100, sap_leave_network);
			// 配对要连的是报文实际来源地址，而不是对方自报的 LAN IP：
			// 新设备常用 WAN 口接主路由，自报 LAN 可能是 192.168.1.1
			// 或与主路由相同的 192.168.10.1，直接用它会连不到或连回自己。
			let src_ip = peer.address ?? msg.ip;
			if (src_ip == "0.0.0.0") src_ip = msg.ip;
			state.discovered[mn] = {
				mac: uc(msg.mac), ip: src_ip,
				lan_ip: msg.ip ?? null,
				name: msg.name, model: msg.model,
				nonce: msg.nonce, last_seen: time(),
			};
			continue;
		}

		let my_th = substr(sha256("wifiroam:" + state.cfg.token), 0, 16);
		if (state.cfg.token == "" || msg.thash != my_th) continue; // foreign net

		// 设备已配置为本网络的成员：清除配对前遗留的发现记录
		delete state.discovered[mn];

		let p = state.peers[mn] ??= { clients: null }; // null = 未收过 report，首轮 diff 抑制
		p.mac = uc(msg.mac);
		p.ip = msg.ip ?? peer.address;
		p.name = msg.name;
		p.model = msg.model;
		p.role = msg.role;
		p.last_seen = time();
		if (msg.role == "cap" && msg.ip)
			state.cap_learned = msg.ip;
	}
}

// 成员 AP 掉线时，把它还挂着「等待回执」的结果条目标记为离线，
// 避免页面上的结果表一直显示推送中
function pending_result_fail(mn, list) {
	if (!list) return;
	for (let r in list.results ?? [])
		if (r.ok == null && (r.ap == maccolon(mn) || r.ap == mn)) {
			r.ok = false;
			r.error = "offline";
		}
}

// ------------------------------------------------------- TCP server (all)
// 断链后复位「推送在途」标记。标记只在请求的完成回调里清除，而连接先于回执
// 断开时回调不一定触发；标记一旦残留，下一次下发会被当成「正在推送」直接
// 跳过，成员 AP 的配置和页面结果就停在旧状态，直到重启守护进程才恢复。
function peer_push_reset(p) {
	p.roam_pushing = false;
	p.bh_pushing = false;
	p.wifi_pushing = false;
	p.guest_pushing = false;
	p.offload_pushing = false;
}

function expire_tick() {
	let now = time();
	let dropped = false;
	for (let mn in keys(state.peers)) {
		if (now - (state.peers[mn].last_seen ?? 0) > PEER_TTL) {
			let p = state.peers[mn];
			push_event("ap_offline", maccolon(mn), p.name ?? "");
			// 成员即将从表里移除，之后触发的 conn_close 找不到它，
			// 在途推送标记和等待中的结果要在这里处理
			peer_push_reset(p);
			for (let l in [ state.last_apply, state.last_backhaul,
			                state.last_wifi, state.last_guest, state.last_offload ])
				pending_result_fail(mn, l);
			if (p.chan) p.chan.disconnect();
			delete state.peers[mn];
			dropped = true;
		}
	}
	// 子 AP 离线后它广播的 BSS 已不可用，邻居报告需要重算
	if (dropped) schedule_neighbor_sync();
	for (let mn in keys(state.discovered))
		if (now - state.discovered[mn].last_seen > DISCOVER_TTL)
			delete state.discovered[mn];
}

function setup_udp() {
	udp_sock = socket.create(socket.AF_INET,
		socket.SOCK_DGRAM | socket.SOCK_NONBLOCK, 0);
	if (!udp_sock) { log("udp create failed"); return; }
	udp_sock.setopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, true);
	udp_sock.setopt(socket.SOL_SOCKET, socket.SO_BROADCAST, true);
	if (!udp_sock.bind("0.0.0.0:" + UDP_PORT)) {
		log("udp bind failed: " + socket.error());
		udp_sock.close(); udp_sock = null;
		exit(1);   // 传输不可用 = 守护进程无意义，fail-fast 交 procd 处置
	}
	uloop.handle(udp_sock.fileno(), udp_rx, uloop.ULOOP_READ);
}

// ---------------------------------------------------------- topology build
function ap_display(mn) {
	if (mn == macnorm(state.self.mac)) return state.self.name;
	let p = state.peers[mn];
	return p ? (p.info?.name ?? p.name ?? maccolon(mn)) : maccolon(mn);
}

// 终端归属表：同一终端可能被多个 AP 的 FDB 学到（对端 WiFi 终端会被
// SAP 侧报成 wired），按 mac 去重，归属优先级：wifi > wired，本机 > 对端
function compute_owner(my, self_mn) {
	let owner = {};
	for (let pass in [ "wifi", "wired" ]) {
		for (let mn, c in my)
			if (!owner[mn] && (c.type ?? "wired") == pass)
				owner[mn] = self_mn;
		for (let pmn, p in state.peers)
			for (let mn, c in p.clients ?? {})
				if (!owner[mn] && (c.type ?? "wired") == pass)
					owner[mn] = pmn;
	}
	return owner;
}

// CAP 视角跨 AP 迁移事件：归属从一台 AP 变到另一台 => roam_move
//（各 AP 本地的 join/leave 事件照旧保留，roam_move 是网络视角的结论）
function owner_events(my) {
	if (state.cfg.role != "cap") return;
	let owner = compute_owner(my, macnorm(state.self.mac));
	if (state.prev_owner != null)
		for (let mn, ap in owner) {
			let old = state.prev_owner[mn];
			if (old == null || old == ap) continue;
			push_event("roam_move", maccolon(mn),
				sprintf("%s → %s", ap_display(old), ap_display(ap)),
				client_name_of(mn, my));
			// 漫游后延迟 2 秒从主路由 ping 一次终端，记录链路延迟；
			// 用路由器到终端的 RTT 近似“漫游时到主路由的延迟”。
			let ip = my[mn]?.ip;
			if (ip == null)
				for (let pmn, p in state.peers) {
					let pc = p.clients?.[mn];
					if (pc?.ip != null) { ip = pc.ip; break; }
				}
			if (ip != null && match(ip, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/)) {
				let cmac = maccolon(mn);
				let cname = client_name_of(mn, my);
				uloop.timer(2000, function() {
					let out = cmd_output(sprintf(
						"ping -c 1 -W 1 -q %s 2>/dev/null", ip));
					let m = match(out, /=\s*([0-9.]+)\/([0-9.]+)\/([0-9.]+)/);
					push_event("roam_ping", cmac,
						m ? (m[2] + " ms") : "timeout", cname);
				});
			}
		}
	state.prev_owner = owner;
}

function client_node(mn, c, parent) {
	let key = device_key(mn);
	let al = device_alias_of(key);
	let pin = pin_of(mn);
	let members = [];
	for (let member in device_members_of(key))
		push(members, maccolon(member));
	return {
		id: key, type: "client",
		name: (al?.name != null && al.name != "") ? al.name :
		      (c.hostname ?? maccolon(mn)),
		custom_name: (al?.name != null && al.name != "") ? al.name : null,
		hostname: c.hostname ?? null,
		ip: c.ip ?? null, mac: c.mac ?? maccolon(mn),
		members, grouped: length(members) > 1,
		isolated: state.aliases.isolated[mn] == true,
		parent,
		conn: {
			type: c.type, band: c.band ?? null, ssid: c.ssid ?? null,
			rssi: c.rssi ?? null,
			tx_rate: c.tx_rate ?? null, rx_rate: c.rx_rate ?? null,
			// 实时速率（Mbps），由站点字节计数差分得到；无采样时为 null
			tx_speed: c.tx_speed ?? null, rx_speed: c.rx_speed ?? null,
			port: c.port ?? null, since: c.since ?? null,
		},
		icon: al?.icon ?? null, note: al?.note ?? null,
		pin, pin_name: pin ? ap_display(pin) : null,
	};
}

function build_topology() {
	let nodes = [];
	let self_mn = macnorm(state.self.mac);
	let myclients = local_clients();

	let ap_nodes = {};
	let self_al = state.aliases.map[self_mn];
	let self_node = {
		id: self_mn, type: "ap", role: state.cfg.role,
		name: (self_al?.name != null && self_al.name != "") ? self_al.name : state.self.name,
		custom_name: (self_al?.name != null && self_al.name != "") ? self_al.name : null,
		model: state.self.model,
		ip: state.self.ip, mac: state.self.mac,
		parent: null, uplink: detect_uplink(),
		firmware: state.self.firmware, uptime: self_uptime(),
		clients: [],
	};
	push(nodes, self_node);
	ap_nodes[self_mn] = self_node;

	let peer_clients = {};
	for (let mn, p in state.peers) {
		let pal = state.aliases.map[mn];
		let pname = (pal?.name != null && pal.name != "") ? pal.name
		                                                 : (p.info?.name ?? p.name ?? mn);
		let n = {
			id: mn, type: "ap",
			role: p.info?.role ?? p.role ?? "sap",
			name: pname,
			custom_name: (pal?.name != null && pal.name != "") ? pal.name : null,
			model: p.info?.model ?? p.model ?? null,
			ip: p.info?.ip ?? p.ip, mac: p.mac ?? maccolon(mn),
			parent: self_mn,
			uplink: p.info?.uplink ?? null,
			firmware: p.info?.firmware ?? null,
			uptime: p.info?.uptime ?? null,
			authed: !!p.authed,
			clients: [],
		};
		push(nodes, n);
		ap_nodes[mn] = n;
		peer_clients[mn] = p.clients ?? {};
	}

	// 按设备组去重归属：同一物理设备的多个 MAC（随机 MAC/双频）合并为一个节点，
	// 同组内优先无线、同类型优先信号更强者
	let owner = compute_owner(myclients, self_mn);
	// 对端（SAP）无 DHCP 服务，其上报终端可能缺 ip/hostname，
	// 用本机 leases/ARP 补全，保证各 AP 下挂设备信息一致
	let leases = parse_leases();
	let neigh = parse_neigh();
	let grouped = {};
	for (let mn, ap in owner) {
		let c = (ap == self_mn ? myclients : peer_clients[ap])[mn];
		if (!c) continue;
		if (c.ip == null)
			c.ip = leases[mn]?.ip ?? neigh[mn]?.ip ?? state.net_names?.[mn]?.ip ?? null;
		if (c.hostname == null)
			c.hostname = leases[mn]?.hostname ?? state.net_names?.[mn]?.hostname ?? null;
		let key = device_key(mn);
		let old = grouped[key];
		let prefer = !old ||
			(c.type == "wifi" && old.c.type != "wifi") ||
			(c.type == old.c.type && c.rssi != null &&
			 (old.c.rssi == null || int(c.rssi) > int(old.c.rssi)));
		if (prefer) grouped[key] = { mn, c, ap };
	}
	for (let key, item in grouped) {
		push(nodes, client_node(item.mn, item.c, item.ap));
		push(ap_nodes[item.ap].clients, key);
	}
	return { nodes, self: self_mn, role: state.cfg.role, now: time() };
}

// ------------------------------------------------ physical device grouping
// 手机/平板会对每个 SSID 使用随机 MAC，同一台设备在拓扑里会变成多条记录。
// 这里按主机名、DHCP clientid、别名、租约接替等证据把 MAC 合并为设备组，
// 组 ID 形如 g<12hex>，并持久化到 aliases.json。人工拆分的组不再自动合并。
function device_host_key(v) {
	return lc(trim(replace(v ?? "", /[_ ]+/g, "-")));
}

function device_generic_host(v) {
	let h = device_host_key(v);
	return h == "" || index([
		"*", "unknown", "localhost", "android", "iphone", "ipad",
		"windows", "desktop", "laptop", "openwrt", "huawei", "xiaomi", "redmi",
	], h) >= 0;
}

function device_group_auto(g) {
	if (!g) return true;
	for (let mn in keys(g.members ?? {}))
		if (state.aliases.isolated[mn]) return false;
	return true;
}

function device_new_group(mn, salt) {
	let gid = "";
	for (let i = 0; i < 20; i++) {
		gid = "g" + substr(sha256(sprintf("device:%s:%s:%d", mn, salt ?? "", i)), 0, 12);
		if (!state.aliases.groups[gid]) break;
	}
	let now = time();
	let members = {};
	members[mn] = { first_seen: now, last_seen: now };
	state.aliases.groups[gid] = { created: now, members };
	state.device_index[mn] = gid;
	return gid;
}

function device_merge_groups(a, b) {
	// 保留创建较早的组 ID；即使当前代表 MAC 或频段改变，配置键也不变
	if (int(state.aliases.groups[a].created ?? 0) > int(state.aliases.groups[b].created ?? 0)) {
		let t = a; a = b; b = t;
	}
	let ga = state.aliases.groups[a], gb = state.aliases.groups[b];
	for (let mn, meta in (gb.members ?? {})) {
		ga.members[mn] = meta;
		state.device_index[mn] = a;
	}
	if (!state.aliases.map[a] && state.aliases.map[b])
		state.aliases.map[a] = state.aliases.map[b];
	delete state.aliases.map[b];
	delete state.aliases.groups[b];
	state.aliases.redirect[b] = a;
	push_event("device_merge", maccolon(keys(gb.members ?? {})[0] ?? ""),
		"→ " + a, device_alias_of(a)?.name ?? "");
	return a;
}

function device_merge_evidence(a, b) {
	let ga = state.aliases.groups[a], gb = state.aliases.groups[b];
	if (!device_group_auto(ga) || !device_group_auto(gb)) return null;
	let simultaneous = false;
	for (let ma in keys(ga.members ?? {}))
		for (let mb in keys(gb.members ?? {}))
			if (state.device_obs[ma]?.online && state.device_obs[mb]?.online)
				simultaneous = true;
	for (let ma, ma_meta in (ga.members ?? {})) {
		for (let mb, mb_meta in (gb.members ?? {})) {
			// 实时观测缺主机名/IP 时回退到成员元数据（上次在线时的记录）
			let oa = state.device_obs[ma] ?? {}, ob = state.device_obs[mb] ?? {};
			let ha = device_host_key(oa.hostname ?? ma_meta.hostname);
			let hb = device_host_key(ob.hostname ?? mb_meta.hostname);
			let same_host = !device_generic_host(ha) && ha == hb;
			let ca = lc(trim(oa.clientid ?? ma_meta.clientid ?? ""));
			let cb = lc(trim(ob.clientid ?? mb_meta.clientid ?? ""));
			if (same_host && length(ca) >= 4 && ca == cb && ca != "*")
				return "dhcp_clientid";
			let aa = device_alias_of(ma), ab = device_alias_of(mb);
			let an = device_host_key(aa?.name), bn = device_host_key(ab?.name);
			if (!device_generic_host(an) && an == bn) return "custom_alias";
			// 同一台设备的 2.4G/5G 双频：主机名相同但 IP/clientid 不同，
			// 且没有同时在线（换频段时旧连接通常先消失）
			if (same_host && !simultaneous) return "dual_band";
			// 同 IP 在短时间内由旧随机 MAC 交给新随机 MAC
			let ia = oa.ip ?? ma_meta.ip, ib = ob.ip ?? mb_meta.ip;
			if (same_host && !simultaneous && ia && ia == ib) {
				let delta = int(oa.ip_ts ?? ma_meta.ip_ts ?? 0) -
				            int(ob.ip_ts ?? mb_meta.ip_ts ?? 0);
				if (delta < 0) delta = -delta;
				if (delta <= 900) return "lease_handover";
			}
		}
	}
	return null;
}

function device_group_refresh() {
	if (state.cfg.role != "cap") return;
	let now = time();
	let obs = {};
	let changed = false;
	let leases = parse_leases();
	for (let mn, l in leases) {
		// 出厂 MAC 也要进 obs：它可能和同名随机 MAC 组是同一台设备
		obs[mn] = {
			hostname: l.hostname, ip: l.ip, clientid: l.clientid,
			expires: l.expires, ip_ts: now, last_seen: now, online: false,
		};
	}
	// 复制一份再并入对端上报的终端：local_clients() 现在带 1s 缓存，
	// 直接往返回值里写会把成员 AP 的终端混进缓存，下一轮 owner_events
	// 会把终端误判成挂在主 AP 下并产生假的跨 AP 迁移事件
	let all = {};
	for (let mn, c in local_clients()) all[mn] = c;
	for (let pmn, p in state.peers)
		for (let mn, c in (p.clients ?? {}))
			if (!all[mn]) all[mn] = c;
	for (let mn, c in all) {
		let o = obs[mn] ??= { ip_ts: now };
		if (c.hostname) o.hostname = c.hostname;
		if (c.ip) { o.ip = c.ip; o.ip_ts = now; }
		o.last_seen = now;
		o.online = true;
	}
	// 已持久化成员在离线期间也保留最后一次租约证据
	for (let gid, g in state.aliases.groups) {
		for (let mn, meta in (g.members ?? {})) {
			if (!obs[mn]) {
				obs[mn] = {};
				for (let k, v in meta) obs[mn][k] = v;
				obs[mn].online = false;
			}
		}
	}
	state.device_obs = obs;
	for (let mn, o in obs) {
		if (!mac_is_random(mn)) continue;
		let gid = state.device_index[mn];
		if (!gid || !state.aliases.groups[gid]) {
			gid = device_new_group(mn, "");
			changed = true;
		}
		let meta = state.aliases.groups[gid].members[mn] ??= { first_seen: now };
		for (let k in [ "hostname", "ip", "clientid", "expires", "ip_ts", "last_seen", "online" ])
			if (o[k] != null) meta[k] = o[k];
	}
	// 一轮可能形成 A+B、再与 C 合并；每次只接受强证据，人工拆分组不参与
	let merged = true;
	while (merged) {
		merged = false;
		let gids = sort(keys(state.aliases.groups));
		for (let i = 0; i < length(gids) && !merged; i++) {
			for (let j = i + 1; j < length(gids); j++) {
				let a = device_key(gids[i]), b = device_key(gids[j]);
				if (a == b || !state.aliases.groups[a] || !state.aliases.groups[b]) continue;
				if (!device_merge_evidence(a, b)) continue;
				device_merge_groups(a, b);
				changed = merged = true;
				break;
			}
		}
	}
	// 出厂 MAC 与随机 MAC 的跨频段合并：同名（非通用名）且没有同时在线
	for (let mn, o in obs) {
		if (mac_is_random(mn) || state.device_index[mn]) continue;
		if (state.aliases.isolated[mn]) continue;
		let rh = o.hostname ?? state.net_names?.[mn]?.hostname;
		if (!rh || device_generic_host(rh)) continue;
		let h = device_host_key(rh);
		let best = null, best_online = false;
		for (let gid, g in state.aliases.groups) {
			if (!device_group_auto(g)) continue;
			for (let mb, meta in (g.members ?? {})) {
				if (!mac_is_random(mb)) continue;
				if (device_host_key(obs[mb]?.hostname ?? meta.hostname ?? "") != h) continue;
				let on = !!(obs[mb]?.online);
				if (best == null || (on && !best_online)) {
					best = gid;
					best_online = on;
				}
			}
		}
		// 两端同时在线时可能真是两台同型号设备，宁可不并
		if (best == null || (o.online && best_online)) continue;
		state.aliases.groups[best].members[mn] = {
			first_seen: o.last_seen ?? now, hostname: rh, ip: o.ip,
			last_seen: o.last_seen, online: o.online,
		};
		state.device_index[mn] = best;
		changed = true;
	}
	device_reindex();
	if (changed) {
		alias_bump();
		alias_save();
		alias_broadcast();
	}
}

function device_ungroup(mac) {
	let mn = macnorm(mac);
	let old = device_key(mn), g = state.aliases.groups[old];
	if (!g?.members?.[mn]) return { ok: false, error: "not_found" };
	let now = time();
	// 出厂 MAC 只是被自动并入同名随机 MAC 组：移出并标记隔离即可
	if (!mac_is_random(mn)) {
		delete g.members[mn];
		state.aliases.isolated[mn] = true;
		device_reindex();
		alias_bump();
		alias_save();
		alias_broadcast();
		return { ok: true, id: mn, mac: maccolon(mn), isolated: true };
	}
	delete g.members[mn];
	state.aliases.isolated[mn] = true;
	let gid = device_new_group(mn, "split:" + now);
	if (!length(keys(g.members))) {
		delete state.aliases.groups[old];
		state.aliases.redirect[old] = gid;
		if (state.aliases.map[old]) {
			state.aliases.map[gid] = state.aliases.map[old];
			delete state.aliases.map[old];
		}
	}
	device_reindex();
	alias_bump();
	alias_save();
	alias_broadcast();
	return { ok: true, id: gid, mac: maccolon(mn), isolated: true };
}

// ---------------------------------------------------------- device history
function devlist_load() {
	try {
		let data = json(fs.readfile(DEVICES_PATH));
		if (type(data) != "object") return;
		for (let key, d in data) {
			if (type(d) != "object") continue;
			d.online = false;
			state.devices[key] = d;
		}
	} catch (e) { /* first boot */ }
}

function devlist_save(force) {
	let now = time();
	if (!state.dev_dirty) return;
	if (!force && now - state.dev_saved < DEVICES_FLUSH) return;
	fs.mkdir(ALIAS_DIR);
	fs.writefile(DEVICES_PATH, sprintf("%.J", state.devices));
	state.dev_saved = now;
	state.dev_dirty = false;
}

function devlist_trim() {
	let total = length(keys(state.devices));
	if (total <= DEVICES_MAX) return;
	let cand = [];
	for (let key, d in state.devices) {
		if (d.online) continue;
		if (state.aliases.map?.[key] || state.aliases.groups?.[key]) continue;
		push(cand, { key, ts: d.last_online ?? d.first_seen ?? 0 });
	}
	// 简单的插入排序，候选通常很少
	for (let i = 1; i < length(cand); i++) {
		let x = cand[i], j = i - 1;
		while (j >= 0 && cand[j].ts > x.ts) { cand[j + 1] = cand[j]; j--; }
		cand[j + 1] = x;
	}
	for (let i = 0; i < length(cand) && total > DEVICES_MAX; i++, total--)
		delete state.devices[cand[i].key];
}

function devlist_merge_entry(dstk, src) {
	let dst = state.devices[dstk];
	if (!dst) { state.devices[dstk] = src; return; }
	if (src.first_seen && (!dst.first_seen || src.first_seen < dst.first_seen))
		dst.first_seen = src.first_seen;
	if (int(src.last_online ?? 0) > int(dst.last_online ?? 0)) {
		dst.last_online = src.last_online;
		dst.mac = src.mac ?? dst.mac;
		dst.ip = src.ip ?? dst.ip;
		dst.hostname = src.hostname ?? dst.hostname;
		dst.ap = src.ap ?? dst.ap;
		dst.conn = src.conn ?? dst.conn;
	} else {
		dst.ip ??= src.ip;
		dst.hostname ??= src.hostname;
	}
	if (int(src.last_offline ?? 0) > int(dst.last_offline ?? 0))
		dst.last_offline = src.last_offline;
	dst.online = dst.online || src.online;
}

function devlist_normalize() {
	let changed = false;
	for (let key in keys(state.devices)) {
		let nk = device_key(key);
		if (nk == key) continue;
		devlist_merge_entry(nk, state.devices[key]);
		delete state.devices[key];
		changed = true;
	}
	if (changed) state.dev_dirty = true;
	return changed;
}

// 全网络当前在线的终端表（与 build_topology 相同的归属与信息补全规则）
function devlist_live() {
	let my = local_clients();
	let self_mn = macnorm(state.self.mac);
	let live = {};
	for (let mn, ap in compute_owner(my, self_mn)) {
		let c = (ap == self_mn ? my : (state.peers[ap]?.clients ?? {}))[mn];
		if (!c) continue;
		let key = device_key(mn);
		let old = live[key];
		let prefer = !old ||
			(c.type == "wifi" && old.c.type != "wifi") ||
			(c.type == old.c.type && c.rssi != null &&
			 (old.c.rssi == null || int(c.rssi) > int(old.c.rssi)));
		if (prefer) live[key] = { mn, c, ap };
	}
	let leases = parse_leases();
	let neigh = parse_neigh();
	for (let key, it in live) {
		if (it.c.ip == null)
			it.c.ip = leases[it.mn]?.ip ?? neigh[it.mn]?.ip ?? state.net_names?.[it.mn]?.ip ?? null;
		if (it.c.hostname == null)
			it.c.hostname = leases[it.mn]?.hostname ?? state.net_names?.[it.mn]?.hostname ?? null;
	}
	return live;
}

function devlist_tick() {
	devlist_normalize();
	let now = time();
	let live = devlist_live();
	let online_now = false;
	for (let key, it in live) {
		let d = state.devices[key];
		if (!d) { d = state.devices[key] = { first_seen: now }; state.dev_dirty = true; }
		if (!d.first_seen) { d.first_seen = now; state.dev_dirty = true; }
		// 只有上线/离线翻转、IP/主机名/接入 AP 变化才需要写闪存。
		// 原来每个 tick 都无条件置脏：只要有终端在线，devices.json 就会
		// 每分钟被重写一次，长期运行会持续磨闪存。
		if (!d.online) { d.online = true; state.dev_dirty = true; }
		let ip = it.c.ip ?? d.ip ?? null;
		let hostname = it.c.hostname ?? d.hostname ?? null;
		if (d.ip != ip || d.hostname != hostname || d.ap != it.ap ||
		    (d.conn ?? null) != (it.c.type ?? null))
			state.dev_dirty = true;
		d.last_online = now;
		d.mac = maccolon(it.mn);
		d.ip = ip;
		d.hostname = hostname;
		d.ap = it.ap;
		d.conn = it.c.type ?? null;
		online_now = true;
	}
	for (let key, d in state.devices) {
		if (!live[key] && d.online) {
			d.online = false;
			d.last_offline = now;
			state.dev_dirty = true;
		}
	}
	devlist_trim();
	// 没有任何变化时，「最近在线」最多每 DEVICES_IDLE_FLUSH 秒落盘一次，
	// 守护进程重启后历史记录里的时间不至于停在很久以前
	if (!state.dev_dirty && online_now && now - state.dev_saved >= DEVICES_IDLE_FLUSH)
		state.dev_dirty = true;
	devlist_save(false);
	return live;
}

function devlist_view() {
	let live = devlist_tick();
	let now = time();
	let out = [];
	for (let key, d in state.devices) {
		let it = live[key];
		let node = it ? client_node(it.mn, it.c, it.ap) : null;
		let al = state.aliases.map[key] ?? device_alias_of(key);
		let custom = (al?.name != null && al.name != "") ? al.name : null;
		let name = custom ?? node?.hostname ?? d.hostname ??
			node?.mac ?? d.mac ?? maccolon(macnorm(key));
		let ap = it?.ap ?? d.ap ?? null;
		let pin = pin_of(key);
		push(out, {
			id: key,
			mac: node?.mac ?? d.mac ?? key,
			members: node?.members ?? [],
			grouped: node?.grouped ?? false,
			name, custom_name: custom,
			hostname: node?.hostname ?? d.hostname ?? null,
			ip: node?.ip ?? d.ip ?? null,
			online: !!it,
			first_seen: d.first_seen ?? null,
			last_online: it ? now : (d.last_online ?? null),
			last_offline: d.last_offline ?? null,
			ap, ap_name: ap ? ap_display(ap) : null,
			conn: node?.conn ?? null,
			icon: al?.icon ?? null, note: al?.note ?? null,
			isolated: node?.isolated ?? false,
			pin, pin_name: pin ? ap_display(pin) : null,
			can_wake: !it,
		});
	}
	// 在线优先、最近在线靠前
	for (let i = 1; i < length(out); i++) {
		let x = out[i], j = i - 1;
		while (j >= 0 && ((out[j].online != x.online) ? (x.online && !out[j].online)
		       : (int(out[j].last_online ?? 0) < int(x.last_online ?? 0)))) {
			out[j + 1] = out[j];
			j--;
		}
		out[j + 1] = x;
	}
	let aps = [ { id: macnorm(state.self.mac), name: state.self.name } ];
	for (let mn in state.peers)
		push(aps, { id: mn, name: ap_display(mn) });
	for (let i = 1; i < length(aps); i++) {
		let x = aps[i], j = i - 1;
		while (j >= 0 && aps[j].name > x.name) { aps[j + 1] = aps[j]; j--; }
		aps[j + 1] = x;
	}
	return { now, devices: out, aps, role: state.cfg.role };
}

// --------------------------------------------------------------- Wake-on-LAN
// 直接发魔术包（6×0xFF + 16×目标 MAC），不依赖 etherwake/wakeonlan
function wol_packet(mn) {
	let raw = "";
	for (let i = 0; i < 12; i += 2)
		raw += chr(hex(substr(mn, i, 2)) ?? 0);
	let pkt = "\xff\xff\xff\xff\xff\xff";
	for (let i = 0; i < 16; i++) pkt += raw;
	return pkt;
}

function wol_send(mn) {
	let sock = socket.create(socket.AF_INET,
		socket.SOCK_DGRAM | socket.SOCK_NONBLOCK, 0);
	if (!sock) return 0;
	try { sock.setopt(socket.SOL_SOCKET, socket.SO_BROADCAST, true); } catch (e) { }
	let pkt = wol_packet(mn);
	let targets = [
		{ address: "255.255.255.255", port: 9 },
		{ address: "255.255.255.255", port: 7 },
	];
	if (state.bcast && state.bcast != "255.255.255.255")
		push(targets, { address: state.bcast, port: 9 });
	let sent = 0;
	for (let t in targets) {
		try {
			if (sock.send(pkt, 0, t) > 0) sent++;
		} catch (e) { }
	}
	sock.close();
	return sent;
}

// ---------------------------------------------------------- internet schedule
// 定时断网规则存放在 wifiroam 的 ban section：
//   mac(原始 MAC 或设备组 ID) / name / timeon(HH:MM) / timeoff(HH:MM) / weekdays
// weekdays 为 "1 2 3"，1=周一 … 7=周日；timeon > timeoff 表示跨午夜。
function ban_hm(v) {
	let m = match(sprintf("%s", v ?? ""), /^([0-9]{1,2}):([0-9]{1,2})$/);
	if (!m) return null;
	let h = int(m[1]), mi = int(m[2]);
	if (h > 23 || mi > 59) return null;
	return h * 60 + mi;
}

function ban_hm_str(mins) {
	return sprintf("%02d:%02d", int(mins / 60), mins % 60);
}

function ban_weekdays(v) {
	let s = "";
	if (type(v) == "array") {
		for (let x in v) s += sprintf("%s", x);
	} else {
		s = replace(sprintf("%s", v ?? ""), /[^0-9]/g, "");
	}
	let out = [];
	for (let i = 0; i < length(s); i++) {
		let d = int(substr(s, i, 1));
		if (d >= 1 && d <= 7 && index(out, d) < 0) push(out, d);
	}
	return sort(out);
}

function ban_read() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	let leases = parse_leases();
	let list = [], seen = {};
	cur.foreach("wifiroam", "ban", function(s) {
		let raw = sprintf("%s", s.mac ?? "");
		let global = raw == "*";
		let mn = global ? "*" : device_key(raw);
		if (!global && (length(mn) != 12 && !match(mn, /^g[0-9a-f]{12}$/))) return;
		if (seen[mn]) return;
		seen[mn] = true;
		let on = ban_hm(s.timeon), off = ban_hm(s.timeoff);
		let days = ban_weekdays(s.weekdays);
		let name = "";
		if (!global) {
			let members = device_members_of(mn);
			let lease_name = length(members) ? leases[members[0]]?.hostname : null;
			name = (s.name ?? "") != "" ? s.name
				: (device_alias_of(mn)?.name ?? lease_name ?? "");
		}
		push(list, {
			sid: s[".name"], mac: mn, global, name,
			timeon: on == null ? BAN_DEFAULT_ON : ban_hm_str(on),
			timeoff: off == null ? BAN_DEFAULT_OFF : ban_hm_str(off),
			weekdays: length(days) ? days : [ 1, 2, 3, 4, 5, 6, 7 ],
		});
	});
	state.ban.list = list;
	return list;
}

function ban_in_window(b, lt, nowmin) {
	if (!length(b.weekdays)) return false;
	let on = ban_hm(b.timeon), off = ban_hm(b.timeoff);
	if (on == null || off == null) return false;
	let wd = lt.wday == 0 ? 7 : lt.wday;
	if (on == off) return index(b.weekdays, wd) >= 0;
	if (on < off) return index(b.weekdays, wd) >= 0 && nowmin >= on && nowmin < off;
	let prev = wd == 1 ? 7 : wd - 1;
	return (index(b.weekdays, wd) >= 0 && nowmin >= on) ||
	       (index(b.weekdays, prev) >= 0 && nowmin < off);
}

function ban_flush_flows() {
	let fam = null, tab = null;
	for (let line in split(cmd_output("nft list flowtables 2>/dev/null"), "\n")) {
		let t = match(line, /^[ \t]*table[ \t]+([a-z0-9]+)[ \t]+([a-z0-9_]+)[ \t]*\{/);
		if (t) { fam = t[1]; tab = t[2]; continue; }
		let f = match(line, /^[ \t]*flowtable[ \t]+([a-z0-9_]+)[ \t]*\{/);
		if (f && fam && tab)
			cmd_output(sprintf("nft flush flowtable %s %s %s 2>/dev/null", fam, tab, f[1]));
	}
}

// 当前已连接终端（本机 + 子 AP 上报），全局上网时段用
function ban_connected_macs() {
	let out = {};
	for (let mn in local_clients()) out[mn] = true;
	for (let pk, p in state.peers)
		for (let mn in (p.clients ?? {})) out[mn] = true;
	return out;
}

function ban_apply(force) {
	let blocked = {}, macs = [];
	if (state.cfg.role == "cap" && state.ban.enabled) {
		let lt = localtime(time());
		let nowmin = int(lt.hour) * 60 + int(lt.min);
		for (let b in ban_read()) {
			if (!ban_in_window(b, lt, nowmin)) continue;
			// 全局规则：当前所有已连接终端（新终端在下个 tick 自动纳入）
			if (b.mac == "*") {
				for (let mn in ban_connected_macs()) {
					if (index(macs, mn) < 0) push(macs, mn);
					blocked[mn] = true;
				}
				continue;
			}
			for (let x in device_members_of(b.mac)) {
				if (index(macs, x) < 0) push(macs, x);
				blocked[x] = true;
			}
		}
	}
	sort(macs);
	state.ban.active = blocked;
	if (state.cfg.role != "cap") {
		if (force || state.ban.sig != "") {
			cmd_output(sprintf("nft delete table inet %s 2>/dev/null", BAN_TABLE));
			state.ban.sig = "";
		}
		return macs;
	}
	let sig = join(",", macs);
	if (!force && sig == state.ban.sig) return macs;
	state.ban.sig = sig;
	cmd_output(sprintf("nft add table inet %s 2>/dev/null", BAN_TABLE));
	cmd_output(sprintf(
		"nft add chain inet %s forward '{ type filter hook forward priority -10; policy accept; }' 2>/dev/null",
		BAN_TABLE));
	cmd_output(sprintf("nft flush chain inet %s forward 2>/dev/null", BAN_TABLE));
	if (length(macs)) {
		let script = "";
		for (let mn in macs)
			script += sprintf("add rule inet %s forward ether saddr %s counter drop\n",
			                  BAN_TABLE, maccolon(mn));
		fs.writefile(BAN_NFT_FILE, script);
		cmd_output(sprintf("nft -f %s 2>/dev/null", BAN_NFT_FILE));
		fs.unlink(BAN_NFT_FILE);
		ban_flush_flows();
	}
	log(sprintf("ban: %d device(s) blocked", length(macs)));
	return macs;
}

function ban_rule_count() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	let n = 0;
	cur.foreach("wifiroam", "ban", function(s) { n++; });
	return n;
}

function ban_reload_enabled() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	let configured = cur.get("wifiroam", "schedule", "enabled");
	state.ban.enabled = configured == null ? ban_rule_count() > 0 : configured == "1";
	return state.ban.enabled;
}

function ban_load() {
	ban_reload_enabled();
	ban_apply(true);
}

function ban_tick() {
	if (state.cfg.role != "cap") return;
	ban_apply(false);
	// 自愈：fw4 的 stop/restart 会清空整张 nft 规则集，本表的规则随之消失，
	// 而签名没变时 ban_apply 不会重建 —— 页面显示「已断网」，终端实际还能上网。
	if (state.ban.sig != "" && nft_table_lost(BAN_TABLE)) {
		state.ban.sig = "";
		ban_apply(false);
	}
}

// --------------------------------------------------------- roam configurator
function roam_md(ssid) { return substr(sha256("md:" + ssid), 0, 4); }
function roam_key0(mac) { return substr(sha256(state.cfg.token + ":r0:" + macnorm(mac)), 0, 32); }
function roam_key1(mac) { return substr(sha256(state.cfg.token + ":r1:" + macnorm(mac)), 0, 32); }

function member_list() {
	let members = [ { mac: state.self.mac, name: state.self.name } ];
	for (let mn, p in state.peers)
		if (p.authed)
			push(members, { mac: p.mac ?? maccolon(mn),
			                name: p.info?.name ?? p.name ?? mn });
	return members;
}

function apply_roam_local(roam, members) {
	let cur = uci.cursor();
	cur.load("wireless");
	let touched = [];
	let self_nasid = uc(macnorm(state.self.mac));

	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.mode && s.mode != "ap") return;
		if (s.wifiroam_guest == "1") return;
		// 回程隐藏 AP 不参与漫游：它的 SSID/加密由回程配置决定
		if (s[".name"] == BACKHAUL_SECTION) return;
		let sid = s[".name"];
		let in_group = roam.enabled && index(roam.ssids ?? [], s.ssid) >= 0;

		if (in_group) {
			// R（802.11r）可单独关闭：关闭时移除全部 FT 相关键，只保留 K/V
			if (roam.r_fast) {
				cur.set("wireless", sid, "ieee80211r", "1");
				cur.set("wireless", sid, "mobility_domain", roam_md(s.ssid));
				cur.set("wireless", sid, "ft_over_ds", roam.ft_over_ds ? "1" : "0");
				cur.set("wireless", sid, "reassociation_deadline", "2000");
				if (roam.ft_mode == "explicit") {
					cur.set("wireless", sid, "ft_psk_generate_local", "0");
					cur.set("wireless", sid, "nas_identifier", self_nasid + "-" + s.ssid);
					cur.set("wireless", sid, "pmk_r1_push", "1");
					let r0 = [], r1 = [];
					for (let m in members) {
						let mm = m.mac;
						push(r0, sprintf("%s,%s-%s,%s", mm, uc(macnorm(mm)), s.ssid, roam_key0(mm)));
						push(r1, sprintf("%s,%s,%s", mm, mm, roam_key1(mm)));
					}
					cur.set("wireless", sid, "r0kh", r0);
					cur.set("wireless", sid, "r1kh", r1);
				} else {
					cur.set("wireless", sid, "ft_psk_generate_local", "1");
					for (let k in [ "nas_identifier", "pmk_r1_push", "r0kh", "r1kh" ])
						cur.delete("wireless", sid, k);
				}
			} else {
				for (let k in [ "ieee80211r", "mobility_domain", "ft_over_ds",
				                "ft_psk_generate_local", "reassociation_deadline",
				                "nas_identifier", "pmk_r1_push", "r0kh", "r1kh" ])
					cur.delete("wireless", sid, k);
			}
			cur.set("wireless", sid, "ieee80211k", "1");
			cur.set("wireless", sid, "rrm_neighbor_report", roam.k_neighbor ? "1" : "0");
			cur.set("wireless", sid, "rrm_beacon_report", roam.k_beacon ? "1" : "0");
			cur.set("wireless", sid, "ieee80211v", "1");
			cur.set("wireless", sid, "bss_transition", roam.v_bss_transition ? "1" : "0");
			push(touched, s.ssid);
		} else {
			// only strip keys we manage, and only if present
			if (cur.get("wireless", sid, "ieee80211r") != null ||
			    cur.get("wireless", sid, "ieee80211k") != null ||
			    cur.get("wireless", sid, "ieee80211v") != null) {
				for (let k in ROAM_KEYS)
					cur.delete("wireless", sid, k);
			}
		}
	});

	cur.commit("wireless");
	state.roam_ver_applied = roam.config_ver ?? state.roam_ver_applied;
	// 整份漫游配置落盘：SAP 的设置页读取本地 uci，只写 ver/enabled 会让
	// 子 AP 显示与主 AP 不一致（SSID 组、FT 模式、k/v 开关等仍是默认值）
	let wc = uci.cursor();
	wc.load("wifiroam");
	let dirty = false;
	let want_ssids = roam.ssids ?? [];
	if (type(want_ssids) != "array") want_ssids = want_ssids == "" ? [] : [ want_ssids ];
	let cur_ssids = wc.get("wifiroam", "roam", "ssids") ?? [];
	if (type(cur_ssids) != "array") cur_ssids = cur_ssids == "" ? [] : [ cur_ssids ];
	let want = {
		enabled: roam.enabled ? "1" : "0",
		r_fast: roam.r_fast ? "1" : "0",
		ft_mode: roam.ft_mode == "explicit" ? "explicit" : "simple",
		ft_over_ds: roam.ft_over_ds ? "1" : "0",
		k_neighbor: roam.k_neighbor ? "1" : "0",
		k_beacon: roam.k_beacon ? "1" : "0",
		v_bss_transition: roam.v_bss_transition ? "1" : "0",
		rssi_profile: roam.rssi_profile ?? "balanced",
		rssi_threshold: "" + (roam.rssi_threshold ?? rssi_preset(roam.rssi_profile)),
		config_ver: "" + state.roam_ver_applied,
	};
	if (join("\n", cur_ssids) != join("\n", want_ssids)) {
		wc.set("wifiroam", "roam", "ssids", want_ssids);
		dirty = true;
	}
	for (let k, v in want) {
		if ((wc.get("wifiroam", "roam", k) ?? "") != v) {
			wc.set("wifiroam", "roam", k, v);
			dirty = true;
		}
	}
	if (dirty) wc.commit("wifiroam");
	uloop.process("/sbin/wifi", [ "reload" ], null,
		function(res) { log("wifi reload rc=" + res); });
	push_event("roam_apply", "",
		sprintf("ver=%d ssids=%d", roam.config_ver ?? 0, length(touched)));
	return { ok: true, touched, ver: state.roam_ver_applied };
}

// 本机实际落盘的 K/V/R：随 push_roam_config 回执上报，主AP可显示各 AP 生效状态
function applied_kvr(ssids) {
	let r = true, k = true, v = true, seen = 0;
	let cur = uci.cursor();
	cur.load("wireless");
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s.mode && s.mode != "ap") return;
		if (s.disabled == "1") return;
		if (s.wifiroam_guest == "1") return;
		if (index(ssids ?? [], s.ssid) < 0) return;
		seen++;
		if (s.ieee80211r != "1" || (s.mobility_domain ?? "") == "") r = false;
		if (s.ieee80211k != "1" || (s.rrm_neighbor_report ?? "0") != "1") k = false;
		if (s.ieee80211v != "1" || (s.bss_transition ?? "0") != "1") v = false;
	});
	return { r: seen > 0 && r, k: seen > 0 && k, v: seen > 0 && v, seen };
}

// ----------------------------------------------------- wireless backhaul
function wifi_radios() {
	let out = [];
	let cur = uci.cursor();
	cur.load("wireless");
	cur.foreach("wireless", "wifi-device", function(s) {
		push(out, {
			name: s[".name"], band: s.band ?? "?",
			disabled: s.disabled == "1",
		});
	});
	return out;
}

function pick_radio(prefer) {
	let radios = wifi_radios();
	for (let r in radios)
		if (!r.disabled && r.name == prefer) return r.name;
	for (let r in radios)
		if (!r.disabled && r.band == "5g") return r.name;
	for (let r in radios)
		if (!r.disabled) return r.name;
	return null;
}

// 读取指定 MAC 在网桥 FDB 中的最近使用年龄（秒）。
// 返回 null 表示无法获取（命令或内核不支持缓存信息）。
function fdb_used_age(mn) {
	let data = cmd_output(`bridge -s fdb show br ${state.brdev} 2>/dev/null`);
	if (data != "") {
		let up = split(trim(fs.readfile("/proc/uptime") ?? "0"), " ");
		let uptime = int(up[0] ?? "0");
		if (uptime > 0) {
			for (let line in split(data, "\n")) {
				let f = split(trim(line), /[ \t]+/);
				if (length(f) < 4) continue;
				if (index(f, "self") >= 0 || index(f, "permanent") >= 0) continue;
				if (macnorm(f[0]) != mn) continue;
				let used = field_after(f, "used");
				if (used == null) return null;
				let secs = int(split(used, "/")[0] ?? "0");
				if (secs <= 0) return null;
				let age = uptime - secs;
				return age > 0 ? age : 0;
			}
		}
	}
	// 部分固件没有 iproute2 的 bridge -s，退回 brctl 的 ageing 列
	data = cmd_output(`brctl showmacs ${state.brdev} 2>/dev/null`);
	for (let line in split(data, "\n")) {
		let f = split(trim(line), /[ \t]+/);
		if (length(f) < 4) continue;
		if (macnorm(f[1]) != mn) continue;
		if (f[2] == "yes") return null;
		let age = int(f[3]);
		return age >= 0 ? age : null;
	}
	return null;
}

// 上级 AP 的 MAC 若出现在以太网口上，说明当前仍有有线回程。
// 此时不能把 STA 桥进 br-lan，否则会形成二层环路；只暂存配置待拔线后自动启用。
// 默认网关（CAP）的 MAC。SAP 的 hello 通道本身也走 br-lan，二层被环路
// 打崩时 state.peers 可能是空的，这时仍然要从 ARP/邻居表里认出 CAP，
// 否则「插上网线」永远检测不到，WDS 会和网线一直并存成环。
function gateway_mac() {
	let out = cmd_output("ip route show default 2>/dev/null");
	let words = split(trim(split(out, "\n")[0] ?? ""), " ");
	let gw = field_after(words, "via");
	// 刚配对的子路由可能还没有默认路由（lan 正在切 DHCP），但 CAP 的 IP
	// 是配对时下发的；用邻居表里的 lladdr 一样能认出上级 AP 的 MAC。
	let cands = [];
	if (gw != null && gw != "") push(cands, gw);
	if ((state.cfg.cap_ip ?? "") != "" && index(cands, state.cfg.cap_ip) < 0)
		push(cands, state.cfg.cap_ip);
	for (let ip in cands) {
		let neigh = cmd_output(sprintf("ip neigh show %s 2>/dev/null", ip));
		let m = match(neigh, /lladdr ([0-9a-fA-F:]{17})/);
		if (m) return macnorm(m[1]);
	}
	return null;
}

function ethernet_uplink_port() {
	// 无线回程 STA 口本身不是有线口。它的名字不一定是 phy*/wl*，
	// 桥接后还会在 FDB 里出现上级 AP 的 MAC，之前会被当成有线回程，
	// 于是把唯一可用的 WDS 链路暂停掉（下挂终端随即断网）。
	let bh_if = "";
	let ws = ubusc.call("network.wireless", "status");
	for (let rn, r in ws ?? {})
		for (let ifc in r.interfaces ?? {})
			if (ifc.section == BACKHAUL_SECTION) bh_if = ifc.ifname ?? "";
	let fdb = parse_fdb();
	// 候选上级 MAC：已配对的 CAP + 默认网关（两者可能是同一台，
	// 后者用于 peers 还没建立或已经被环路打断的情况）
	let cands = {};
	for (let mn, p in state.peers) {
		let role = p.info?.role ?? p.role;
		if (role == "cap") cands[mn] = true;
	}
	let gwm = gateway_mac();
	if (gwm) cands[gwm] = true;
	for (let mn in cands) {
		let port = fdb[mn];
		if (!port) continue;
		if (port == bh_if) continue;
		// 端口名必须是真实存在的网络接口。此固件没有 iproute2 的 bridge
		// 命令时 parse_fdb() 会退回 brctl showmacs，端口列是纯数字（如 7），
		// 这种"口"只是网桥内部编号，不是有线网卡，绝不能据此暂停无线回程。
		if (match(port, /^[0-9]+$/) != null) continue;
		if (!fs.access("/sys/class/net/" + port)) continue;
		// 还必须是本网桥的成员口，避免拿到其它桥/旧名字
		if (!fs.access("/sys/class/net/" + state.brdev + "/brif/" + port))
			continue;
		if (index(port, "phy") == 0 || index(port, "wl") == 0 ||
		    index(port, "vap") == 0 || index(port, "br") == 0)
			continue;
		// 只认真正的以太网口：无线 vif / 网桥 / VLAN 都没有 phy80211
		// 或 wireless 标记，避免把桥接出来的软接口当成有线回程
		if (fs.access("/sys/class/net/" + port + "/phy80211") ||
		    fs.access("/sys/class/net/" + port + "/wireless"))
			continue;
		// FDB 条目在拔线后会保留到 ageing 超时（默认 300s），
		// 以端口 carrier 为准，避免拔线后 WDS STA 被长时间误暂停；
		// carrier 不可读（VLAN/bond 等）时保留 FDB 判断。
		let carrier = "";
		try { carrier = trim(fs.readfile("/sys/class/net/" + port + "/carrier") ?? ""); } catch (e) {}
		if (carrier == "0") continue;
		// carrier 在位仍可能是陈旧条目：例如把电脑插到了原来连接
		// 主路由的同一个口。FDB used 超过 30s 说明主路由已不再从
		// 该口发流量，按未连接处理，让 WDS STA 立即恢复。
		let age = fdb_used_age(mn);
		if (age != null && age > 30) {
			log(sprintf("backhaul: ignore stale wired FDB entry %s on %s (age %ds)",
			            maccolon(mn), port, age));
			continue;
		}
		return port;
	}
	return null;
}

// ---- wireless backhaul capability probing -------------------------
function caps_kernel() {
	return trim(fs.readfile("/proc/sys/kernel/osrelease") ?? "");
}

// wpad 变体判定。apk 的包名是 name-version（版本号直接跟在名称后），
// opkg 的 name 与版本分列，因此两种格式都要识别，不能只匹配无版本名。
// 完整版（wpad / wpad-<ssl>）与 wpad-mesh-* 都编译了 802.11s；
// wpad-basic-* 与 wpad-mini 没有。
function caps_wpad_mesh() {
	let out = "";
	if (fs.access("/usr/bin/apk") || fs.access("/sbin/apk"))
		out = cmd_output("apk list --installed 2>/dev/null | awk '{print $1}'");
	if (out == "")
		out = cmd_output("opkg list-installed 2>/dev/null | awk '{print $1}'");
	let full = false;
	for (let line in split(out, "\n")) {
		let n = trim(line);
		if (n == "") continue;
		// 排除精简版后，其余 wpad 变体（wpad / wpad-<ssl> / wpad-mesh-* / wpad-full）
		// 都带 802.11s 支持；apk 的包名后面紧跟 -版本号，无需拆版本。
		if (!match(n, /^wpad/)) continue;
		if (match(n, /^wpad-basic/) || match(n, /^wpad-mini/)) continue;
		full = true;
	}
	return full;
}

function caps_driver(iface) {
	let p = trim(cmd_output(sprintf(
		"readlink -f /sys/class/net/%s/device/driver 2>/dev/null", iface)));
	if (p != "") {
		let parts = split(p, "/");
		return parts[length(parts) - 1];
	}
	return trim(cmd_output(sprintf(
		"ethtool -i %s 2>/dev/null | awk '/^driver:/{print $2}'", iface)));
}

function caps_iw_ifaces() {
	let out = cmd_output("iw dev 2>/dev/null");
	let phy = "", list = [], cur = null;
	for (let line in split(out, "\n")) {
		let t = trim(line);
		let m = match(t, /^phy#([0-9]+)$/);
		if (m) { phy = "phy" + m[1]; continue; }
		let im = match(t, /^Interface\s+(\S+)$/);
		if (im) {
			cur = { name: im[1], phy, channel: null, freq: null, type: "" };
			push(list, cur);
			continue;
		}
		if (!cur) continue;
		if (substr(t, 0, 5) == "type ") { cur.type = lc(trim(substr(t, 5))); continue; }
		let cm = match(t, /^channel\s+([0-9]+)\s+\(([0-9]+)\s+MHz\)/);
		if (cm) { cur.channel = int(cm[1]); cur.freq = int(cm[2]); }
	}
	return list;
}

function caps_iw_phys() {
	let out = cmd_output("iw phy 2>/dev/null");
	let list = [], cur = null, section = "", band = null;
	for (let line in split(out, "\n")) {
		let t = trim(line);
		let m = match(t, /^Wiphy\s+(phy[0-9]+)$/);
		if (m) {
			cur = { phy: m[1], modes: [], combos: [], bands: [] };
			push(list, cur);
			section = ""; band = null;
			continue;
		}
		if (!cur) continue;
		if (t == "Supported interface modes:") { section = "modes"; continue; }
		if (t == "valid interface combinations:") { section = "combo"; continue; }
		if (match(t, /^Band\s+[0-9]+:/)) {
			band = { freq: 0 };
			push(cur.bands, band);
			section = "band";
			continue;
		}
		if (substr(t, 0, 2) == "* ") {
			if (section == "modes") {
				push(cur.modes, lc(trim(substr(t, 2))));
				continue;
			}
			if (section == "combo") {
				push(cur.combos, t);
				continue;
			}
		}
		if (section == "band" && band && !band.freq) {
			let fm = match(t, /([0-9]{4,5})\s+MHz/);
			if (fm) band.freq = int(fm[1]);
		}
	}
	for (let p in list) {
		let bands = [];
		for (let b in p.bands) {
			let f = b.freq;
			if (!f) continue;
			let name = f < 3000 ? "2g" : (f < 5900 ? "5g" : "6g");
			if (index(bands, name) < 0) push(bands, name);
		}
		p.bands = bands;
	}
	return list;
}

function caps_combo_info(combos) {
	let info = { ap_plus_mesh: false, ap_plus_sta: false,
	             max_ifaces: 0, diff_channel: false };
	for (let line in combos) {
		let s = lc(line);
		let has_ap = index(s, "ap") >= 0;
		if (has_ap && index(s, "mesh point") >= 0) info.ap_plus_mesh = true;
		if (has_ap && index(s, "managed") >= 0) info.ap_plus_sta = true;
		let total = match(s, /total\s*<=\s*([0-9]+)/);
		if (total && int(total[1]) > info.max_ifaces) info.max_ifaces = int(total[1]);
		let ch = match(s, /#channels\s*<=\s*([0-9]+)/);
		if (ch && int(ch[1]) > 1) info.diff_channel = true;
	}
	return info;
}

function caps_signature(ifaces, phys) {
	let parts = [ caps_kernel() ];
	for (let i in ifaces) push(parts, i.name + ":" + caps_driver(i.name));
	for (let p in phys) push(parts, p.phy);
	sort(parts);
	return join("|", parts);
}

// 无需运行 iw 的轻量驱动签名，用于缓存失效判断
function caps_sys_driver_sig() {
	let parts = [];
	for (let p in fs.glob("/sys/class/net/*/device/driver")) {
		let link = "";
		try { link = fs.readlink(p) ?? ""; } catch (e) {}
		push(parts, p + "=" + link);
	}
	sort(parts);
	return join("|", parts);
}

// 无线相关组件的时间戳签名：安装或卸载 wpad-mesh 后
// mtime 变化，缓存随之失效，用户装完包刷新页面即可看到新能力。
function caps_pkg_sig() {
	let parts = [];
	for (let p in [ "/usr/sbin/wpad", "/usr/sbin/hostapd",
	                "/etc/init.d/wpad" ]) {
		let st = null;
		try { st = fs.stat(p); } catch (e) {}
		push(parts, p + ":" + (st ? (st.mtime ?? 0) : 0));
	}
	return join("|", parts);
}

function backhaul_caps(force) {
	let kernel = caps_kernel();
	let sys_sig = caps_sys_driver_sig();
	let pkg_sig = caps_pkg_sig();
	if (!force) {
		try {
			let cached = json(fs.readfile(BACKHAUL_CAPS_PATH) ?? "null");
			if (type(cached) == "object" && cached.caps_ver == CAPS_VER &&
			    cached.role == state.cfg.role &&
			    cached.kernel == kernel && cached.sys_sig == sys_sig &&
			    cached.pkg_sig == pkg_sig) {
				let valid = true;
				for (let phy in cached.phy_ids ?? [])
					if (!fs.access("/sys/class/ieee80211/" + phy))
						valid = false;
				if (valid) return cached;
			}
		} catch (e) {}
	}
	let ifaces = caps_iw_ifaces();
	let phys = caps_iw_phys();
	let sig = caps_signature(ifaces, phys);
	let caps = {
		model: state.self.model ?? "OpenWrt",
		driver: "", phy_ids: [], radios: [], wireless: false,
		caps: {
			mesh: { ok: false, reason: "未检测到无线网卡" },
			wds: { ok: false, reason: "未检测到无线网卡" },
		},
		combo: { ap_plus_mesh: false, ap_plus_sta: false, declared: false },
		role: state.cfg.role,
		ts: time(), kernel, sig, sys_sig, pkg_sig, caps_ver: CAPS_VER,
	};
	if (!length(fs.glob("/sys/class/ieee80211/*"))) {
		fs.mkdir(ALIAS_DIR);
		fs.writefile(BACKHAUL_CAPS_PATH, sprintf("%J", caps));
		return caps;
	}
	caps.wireless = true;
	if (!length(phys)) {
		let reason = "无法读取无线 PHY 能力（iw 不可用）";
		caps.caps = {
			mesh: { ok: false, reason },
			wds: { ok: false, reason },
		};
		fs.mkdir(ALIAS_DIR);
		fs.writefile(BACKHAUL_CAPS_PATH, sprintf("%J", caps));
		return caps;
	}
	let drivers = {};
	for (let i in ifaces) {
		let d = caps_driver(i.name);
		if (d != "") drivers[d] = true;
	}
	caps.driver = join(",", keys(drivers));
	let has_mesh_point = false, has_ap = false;
	for (let p in phys) {
		push(caps.phy_ids, p.phy);
		if (index(p.modes, "mesh point") >= 0) has_mesh_point = true;
		if (index(p.modes, "ap") >= 0) has_ap = true;
		let ci = caps_combo_info(p.combos);
		if (length(p.combos)) caps.combo.declared = true;
		if (ci.ap_plus_mesh) caps.combo.ap_plus_mesh = true;
		if (ci.ap_plus_sta) caps.combo.ap_plus_sta = true;
		let names = [];
		for (let i in ifaces)
			if (i.phy == p.phy) push(names, i.name);
		push(caps.radios, {
			phy: p.phy, band: join(",", p.bands), ifaces: names,
			max_interfaces: ci.max_ifaces, allow_diff_channel: ci.diff_channel,
		});
	}
	let wpad_mesh = caps_wpad_mesh();
	// 驱动未上报组合信息时不据此否决，交给运行时自检判断。
	// CAP 只需要 AP；SAP/未组网设备需要 AP+STA 并发跑回程客户端。
	let combo_unknown = !caps.combo.declared;
	let need_sta = state.cfg.role != "cap";
	if (!has_mesh_point)
		caps.caps.mesh = { ok: false, reason: "驱动未声明 mesh point 接口" };
	else if (!wpad_mesh)
		caps.caps.mesh = { ok: false, reason: "wpad 未包含 mesh 支持" };
	else if (!caps.combo.ap_plus_mesh && !combo_unknown)
		caps.caps.mesh = { ok: false, reason: "接口组合不支持 AP+mesh 并发" };
	else
		caps.caps.mesh = { ok: true, reason: "支持 802.11s" };

	// WDS 的 SAP 侧需要在本机 AP 运行的同时再建一个回程 STA，
	// 因此要求 AP+STA 并发；驱动未上报组合信息时交给
	// 运行时自检判断。ath11k/ath10k 的 4addr 还额外依赖 TX/组播修复，
	// 这里标记为高风险，最终由数据面自检（lan 是否拿到 CAP 网段地址）
	// 决定是否降级。
	caps.caps.wds = { ok: false, reason: "驱动未声明 AP 接口" };
	if (has_ap) {
		if (need_sta && !caps.combo.ap_plus_sta && !combo_unknown) {
			caps.caps.wds = { ok: false,
				reason: "接口组合不支持 AP+STA 并发" };
		} else if (match(lc(caps.driver), /ath1[01]k/) != null) {
			caps.caps.wds = { ok: true, risky: true,
				reason: "支持 WDS（ath11k/ath10k 4addr 需通过数据面自检）" };
		} else {
			caps.caps.wds = { ok: true,
				reason: "支持 WDS（AP + 运行时自检）" };
		}
	}

	fs.mkdir(ALIAS_DIR);
	fs.writefile(BACKHAUL_CAPS_PATH, sprintf("%J", caps));
	return caps;
}

function backhaul_caps_mark(mode, reason) {
	let caps = backhaul_caps(false);
	if (caps.caps && type(caps.caps[mode]) == "object") {
		caps.caps[mode].ok = false;
		caps.caps[mode].reason = reason;
		fs.mkdir(ALIAS_DIR);
		fs.writefile(BACKHAUL_CAPS_PATH, sprintf("%J", caps));
	}
}

// 自检成功后清掉之前写下的「不可用」标记。caps.json 是持久化的：只写不
// 清会让页面一直显示 ✗，下一次保存还会按 wired_only 下发并把隐藏回程 AP
// 删掉，成员 AP 随即掉线。重新探测一次即可恢复原始 reason。
function backhaul_caps_ok(mode) {
	let caps = backhaul_caps(false);
	if (caps.caps && type(caps.caps[mode]) == "object" && !caps.caps[mode].ok)
		backhaul_caps(true);
}

function backhaul_mode_ok(caps, mode) {
	if (mode == "wired_only") return true;
	if (!caps.wireless) return false;
	if (mode == "mesh")
		return caps.caps.mesh.ok &&
		       (caps.combo.ap_plus_mesh || !caps.combo.declared);
	if (mode == "wds") return caps.caps.wds.ok;
	return false;
}

function select_backhaul_mode(caps, requested) {
	if (!caps.wireless) return "wired_only";
	if (requested && requested != "auto") {
		return backhaul_mode_ok(caps, requested) ? requested : null;
	}
	// 无线回程只保留 WDS，mesh 仅保留手动模式。
	if (backhaul_mode_ok(caps, "wds")) return "wds";
	return "wired_only";
}

function pick_backhaul_radio(bh, role) {
	let cur = uci.cursor();
	cur.load("wireless");
	let used = {};
	cur.foreach("wireless", "wifi-iface", function(s) {
		if (s[".name"] == BACKHAUL_SECTION) return;
		if (s.mode && s.mode != "ap") return;
		if (s.wifiroam_guest == "1") return;
		if (s.device) used[s.device] = true;
	});
	let enabled = [];
	for (let r in wifi_radios()) if (!r.disabled) push(enabled, r);
	if (role == "cap" && (bh.device ?? "") != "")
		for (let r in enabled)
			if (r.name == bh.device) return r;
	if (role == "sap" && (bh.band ?? "") != "") {
		for (let r in enabled)
			if (r.band == bh.band) return r;
		return null;
	}
	for (let r in enabled) if (!used[r.name]) return r;
	for (let r in enabled) if (r.band == "5g") return r;
	return enabled[0] ?? null;
}

function backhaul_channel(dev, band, role, bh) {
	let cur = uci.cursor();
	cur.load("wireless");
	let existed = cur.get("wireless", dev, "channel");
	if (role == "sap" && (bh.channel ?? "") != "") return bh.channel;
	if (existed != null && match("" + existed, /^[0-9]+$/)) return "" + existed;
	if ((bh.channel ?? "") != "") return bh.channel;
	if (band == "2g") return "6";
	if (band == "6g") return "37";
	return "36";
}

backhaul_ifname = function() {
	let st = ubusc.call("network.wireless", "status") ?? {};
	for (let rname, r in st)
		for (let i, ifc in r.interfaces ?? {})
			if (ifc.section == BACKHAUL_SECTION) return ifc.ifname;
	return "";
};

// WDS 回程是一对一的点对点链路。hairpin 会把从这个口收到的广播再从
// 同一个口发回去，两端桥都开着时就变成「A→B→A→B」的回声，内核日志里
// 表现为 br-lan: received packet on <回程口> with own address as source
// address，同时把 FDB 打乱、把下挂终端的 DHCP/NDP 冲掉。回程口不需要
// 客户端互访，直接关掉 hairpin。
function backhaul_hairpin_off() {
	let n = backhaul_ifname();
	if (n == "") return;
	let p = sprintf("/sys/class/net/%s/brport/hairpin_mode", n);
	if (!fs.access(p)) return;
	let cur = trim(fs.readfile(p) ?? "");
	if (cur == "0") return;
	try {
		fs.writefile(p, "0");
		log(sprintf("backhaul: hairpin disabled on %s", n));
	} catch (e) {}
}

// WDS 是 4addr 桥，IPv6 依赖组播（RA / NS / NA）。br-lan 开着组播 snooping
// 时，桥只把组播转发给「记录过加入」的端口，4addr 回程口在 ethtool/驱动
// 层看不到 MLD 报告，经常拿不到这份记录 —— 结果就是 IPv4（DHCP 走广播）
// 正常、IPv6 一个地址都拿不到。WDS 回程在用期间把 snooping 关掉，退出
// 组网时按原值恢复。
function backhaul_ipv6_tune(on) {
	let p = sprintf("/sys/class/net/%s/bridge/multicast_snooping", state.brdev);
	if (!fs.access(p)) return;
	let cur = trim(fs.readfile(p) ?? "");
	if (on) {
		if (cur != "1") return;
		state.mc_snoop_saved = cur;
		try {
			fs.writefile(p, "0");
			log("backhaul: multicast snooping disabled on " + state.brdev);
		} catch (e) {}
		return;
	}
	if (state.mc_snoop_saved == null) return;
	if (cur != state.mc_snoop_saved) {
		try { fs.writefile(p, state.mc_snoop_saved); } catch (e) {}
	}
	state.mc_snoop_saved = null;
}

// 退出组网：删掉 CAP 下发的无线回程接口，回到未配对状态
function sap_backhaul_clear() {
	let cur = uci.cursor();
	cur.load("wireless");
	let exists = cur.get("wireless", BACKHAUL_SECTION) != null;
	backhaul_ipv6_tune(false);
	if (exists) {
		cur.delete("wireless", BACKHAUL_SECTION);
		cur.commit("wireless");
	}
	let wc = uci.cursor();
	wc.load("wifiroam");
	wc.set("wifiroam", "backhaul", "enabled", "0");
	wc.set("wifiroam", "backhaul", "active_mode", "");
	wc.commit("wifiroam");
	if (exists)
		uloop.process("/sbin/wifi", [ "reload" ], null, function() {});
}

function apply_backhaul_local(bh, role) {
	let requested = bh.mode ?? "auto";
	// 回程接口重建/reload 之前先判定一次有线：reload 会把 FDB 和桥端口
	// 清空，之后再查往往查不到 CAP 的 MAC，于是把 STA 又桥回去，
	// 看起来就是「一开启就切无线、不管网线」。
	// 顺手把结果记进 state，后面的 1s 轮询只看 carrier，不必再 fork。
	if (role == "sap") {
		let p = ethernet_uplink_port();
		if (p != null) {
			state.bh_wired_port = p;
			state.bh_wired_last = time();
		}
	}
	// 已下线的模式（relayd）不再有下发分支，统一按 WDS 处理
	if (requested != "auto" && requested != "mesh" && requested != "wds" &&
	    requested != "wired_only")
		requested = "wds";
	let caps = backhaul_caps(false);
	let mode = requested;
	if (mode == "auto") {
		let active = bh.active_mode ?? "";
		if (role == "sap" && (active == "mesh" || active == "wds"))
			mode = active;
		else
			mode = select_backhaul_mode(caps, "auto") ?? "wired_only";
	}

	let cur = uci.cursor();
	cur.load("wireless");
	let exists = cur.get("wireless", BACKHAUL_SECTION) != null;
	let ver = bh.config_ver ?? 0;
	let dev = null, band = "", ch = "";

	if (bh.enabled && mode != "wired_only" &&
	    (bh.ssid ?? "") != "" && (bh.key ?? "") != "") {
		let radio = pick_backhaul_radio(bh, role);
		if (!radio) return { ok: false, error: "no_radio" };
		dev = radio.name;
		band = radio.band;
		ch = backhaul_channel(dev, band, role, bh);
		if ((mode == "mesh" || mode == "wds") && ch == "")
			return { ok: false, error: "no_channel" };
	}

	// 需要无线回程却拿不到 radio / 信道：绝不能把缺字段的段写进 UCI。
	// device 为空时 hostapd 会直接拆掉回程 AP，两端一起断 15s 以上，
	// 而且下次 reload 时又把同一个坏段写回去。
	if (bh.enabled && mode != "wired_only" && dev == null)
		return { ok: false, error: "backhaul_incomplete" };

	// IPv6 组播要穿过 4addr 回程，WDS 在用期间关掉 br-lan 的组播 snooping
	backhaul_ipv6_tune(bh.enabled && mode == "wds");

	// 目标配置：null 表示整段删除。每一项都要和 UCI 里的现值比，
	// 全部一致就不 commit、不 reload —— 原来每次都无条件重写 +
	// wifi reload，CAP 只是重发一次相同配置也会把整块射频重启，
	// 全网断开 15s 以上（现场 14:22:50、14:36:56 两次都是这样）。
	const BH_KEYS = [ "device", "mode", "ssid", "mesh_id", "mesh_fwding",
	                  "encryption", "key", "network", "wds", "hidden",
	                  "disabled", "ifname" ];
	let want = null;
	if (bh.enabled && mode != "wired_only") {
		want = { device: dev, network: "lan", disabled: "0" };
		if (mode == "mesh") {
			want.mode = "mesh";
			want.mesh_id = bh.ssid;
			want.mesh_fwding = "1";
			// 802.11s 在 LuCI 的加密兼容表里只接受 SAE（WPA3），
			// 用 psk2+ccmp 会被判定不兼容且无法建链
			want.encryption = "sae";
			want.key = bh.key;
		} else {
			want.mode = role == "cap" ? "ap" : "sta";
			want.ssid = bh.ssid;
			want.encryption = "psk2+ccmp";
			want.key = bh.key;
			want.wds = "1";
			if (role == "cap") want.hidden = "1";
		}
	}
	let want_ch = (mode == "mesh" || mode == "wds") ? ch : "";
	let dirty = false;
	if (want == null) {
		if (exists) {
			cur.delete("wireless", BACKHAUL_SECTION);
			dirty = true;
		}
	} else {
		if (!exists) {
			if (!cur.set("wireless", BACKHAUL_SECTION, "wifi-iface"))
				return { ok: false, error: "wireless_failed" };
			exists = true;
			dirty = true;
		}
		for (let k in BH_KEYS) {
			let cv = cur.get("wireless", BACKHAUL_SECTION, k);
			let wv = want[k];
			if (wv == null) {
				if (cv != null) {
					cur.delete("wireless", BACKHAUL_SECTION, k);
					dirty = true;
				}
			} else if (cv == null || "" + cv != "" + wv) {
				cur.set("wireless", BACKHAUL_SECTION, k, wv);
				dirty = true;
			}
		}
	}
	// 信道与 radio 开关同理：只有真的不同才写
	if (dev != null && want_ch != "") {
		let cv = cur.get("wireless", dev, "channel");
		if (cv == null || "" + cv != "" + want_ch) {
			cur.set("wireless", dev, "channel", want_ch);
			dirty = true;
		}
	}
	if (dev != null) {
		let cd = cur.get("wireless", dev, "disabled");
		if (cd != null && "" + cd != "0") {
			cur.set("wireless", dev, "disabled", "0");
			dirty = true;
		}
	}
	if (dirty) cur.commit("wireless");

	let wc = uci.cursor();
	wc.load("wifiroam");
	wc.set("wifiroam", "backhaul", "enabled", bh.enabled ? "1" : "0");
	wc.set("wifiroam", "backhaul", "mode", requested);
	wc.set("wifiroam", "backhaul", "active_mode", mode);
	wc.set("wifiroam", "backhaul", "ssid", bh.ssid ?? BACKHAUL_DEFAULT_SSID);
	wc.set("wifiroam", "backhaul", "key", bh.key ?? "");
	wc.set("wifiroam", "backhaul", "device",
		dev != null ? dev : (bh.device ?? ""));
	wc.set("wifiroam", "backhaul", "channel",
		(mode == "mesh" || mode == "wds") ? ch : "");
	// SAP 需要按 CAP 选择的频段挑 radio；WDS 也要下发 band
	wc.set("wifiroam", "backhaul", "band",
		mode == "wired_only" ? "" : band);
	wc.set("wifiroam", "backhaul", "config_ver", "" + ver);
	wc.commit("wifiroam");
	state.backhaul_ver_applied = ver;
	if (role == "sap") state.bh_ip_refreshed = false;

	if (!dirty) {
		// 配置没变：不 reload。这是最常见的一条路径（CAP 只是把当前配置
		// 重发一次，或自检失败后重新 apply 同一种方式），原实现会让整块
		// 射频重启、全网断开 15s 以上，纯粹是无谓的掉线。
		log(sprintf("backhaul: config unchanged (%s ch=%s), skip reload",
		            mode, want_ch == "" ? "-" : want_ch));
		state._bh_ifname = null;
		state._bh_cfg = null;
		backhaul_after_apply(role);
		push_event("backhaul_apply", "",
			sprintf("ver=%d %s (unchanged)", ver, mode));
		return { ok: true, ver, mode, channel: ch, band,
		         fallback: mode != requested, error: null };
	}

	state._bh_ifname = null;
	state._bh_cfg = null;
	uloop.process("/sbin/wifi", [ "reload" ], null, function(res) {
		log("backhaul wifi reload rc=" + res);
		// reload 会重建桥端口，hairpin 会回到默认值，必须重新关掉
		backhaul_hairpin_off();
		// SAP：reload 后 netifd 会按 network=lan 把上联口桥回去，
		// 网线在位时这就是一条环路，连打几拍尽快摘掉（backhaul_after_apply）
		backhaul_after_apply(role);
		uloop.timer(3000, function() {
			backhaul_selfcheck(mode, ver, role, 0);
		});
	});
	push_event("backhaul_apply", "",
		sprintf("ver=%d %s%s", ver, mode,
		        (mode == "mesh" || mode == "wds") ? " ch=" + ch : ""));
	return { ok: true, ver, mode, channel: ch, band,
	         fallback: mode != requested, error: null };
}

// 数据面验证：WDS 关联成功不代表二层桥接可用。SAP 只有在 lan
// 从 CAP 网段拿到 DHCP 地址时才算真正可用；CAP 侧无法直接验证，交给
// SAP 自检和断链后的定期强制自检。
function ipv4_same_subnet(ip, net_ip, mask) {
	let a = split(ip, "."), b = split(net_ip, ".");
	if (length(a) != 4 || length(b) != 4) return false;
	let m = int(mask ?? 24);
	if (m <= 0 || m > 32) m = 24;
	for (let i = 0; i < 4; i++) {
		let bits = m - i * 8;
		if (bits <= 0) break;
		let mm = bits >= 8 ? 255 : (256 - (1 << (8 - bits)));
		if ((int(a[i]) & mm) != (int(b[i]) & mm)) return false;
	}
	return true;
}

function backhaul_data_ok() {
	let st = ubusc.call("network.interface.lan", "status") ?? {};
	let ip = st?.["ipv4-address"]?.[0]?.address ?? null;
	if (!ip) return false;
	let cap_ip = state.cfg.cap_ip != "" ? state.cfg.cap_ip : (state.cap_learned ?? "");
	let ping_ok = false;
	if (cap_ip != "") {
		let mask = st?.["ipv4-address"]?.[0]?.mask ?? 24;
		if (!ipv4_same_subnet(ip, cap_ip, mask)) return false;
		ping_ok = trim(cmd_output(sprintf(
			"ping -c 1 -W 2 %s 2>/dev/null | grep -c 'bytes from'", cap_ip))) != "0";
		if (!ping_ok)
			log(sprintf("backhaul: lan %s up but CAP %s did not answer ping", ip, cap_ip));
	}
	// DHCP 地址落在 CAP 网段即可；静态地址还要求能触达 CAP，
	// 避免升级前遗留的旧静态 IP 被误判成回程可用。
	if ((st.proto ?? "") != "" && st.proto != "dhcp" && cap_ip != "" && !ping_ok)
		return false;
	return true;
}

// 无线回程下 netifd 可能不会因为 STA 加入网桥而重新拉起 lan；
// 自检发现 link up 但 lan 无地址时，兜底 ifup lan。
// 注意：ifup lan 会给正在跑的 udhcpc 发 SIGTERM，DHCP 握手被打断后要从头
// discover（日志里「broadcasting select … 紧接着 received SIGTERM」就是），
// 所以只在 lan 上根本没有 DHCP 客户端时兜底，并且最多 60s 一次。
function backhaul_recover_lan(mode, tries) {
	let now = time();
	if (state.bh_recover_ts && now - state.bh_recover_ts < 60) return;
	if (trim(cmd_output("pidof udhcpc 2>/dev/null")) != "") return;
	state.bh_recover_ts = now;
	log("backhaul: lan has no IP and no dhcp client, trying ifup lan");
	uloop.process("/sbin/ifup", [ "lan" ], null, function() {});
}

// 应用后自检：失败则标记该模式不可用，本地切到下一个候选；
// CAP 还会把新配置推给成员 AP。
backhaul_selfcheck = function(mode, ver, role, tries, force) {
	if (mode == "wired_only" || mode == "") return;
	if (role == "sap") {
		// 网线在位时 STA 被 backhaul_tick 主动禁用，此时无法自检也不应判失败
		if (ethernet_uplink_port()) return;
	} else if (!force) {
		// CAP：没有已认证成员，或成员全部走有线时都无法验证无线链路
		let has_peer = false, need_wireless = false;
		for (let mn, p in state.peers) {
			if (!p.authed) continue;
			has_peer = true;
			if ((p.info?.uplink?.type ?? "") != "wired") need_wireless = true;
		}
		if (!has_peer || !need_wireless) return;
	}
	let ifname = backhaul_ifname();
	let ok = false;
	if (mode == "mesh") {
		ok = ifname != "" &&
		     trim(cmd_output(sprintf("iw dev %s station dump 2>/dev/null", ifname))) != "";
	} else if (mode == "wds") {
		if (role == "cap") {
			// 主路由侧看隐藏 AP 上有没有已关联的成员 AP。用 hostapd 的
			// 客户端表判断：部分 ath11k 固件对 WDS(4addr) 站点不返回
			// iw station dump，靠它判断会把正常链路误判成自检失败。
			let n = 0;
			if (ifname != "") {
				let res = ubusc.call("hostapd." + ifname, "get_clients");
				if (res?.clients) n = length(keys(res.clients));
			}
			if (n == 0 && ifname != "") {
				let st = trim(cmd_output(sprintf("iw dev %s station dump 2>/dev/null", ifname)));
				if (st != "") n = 1;
			}
			ok = n > 0;
			if (!ok)
				log(sprintf("backhaul selfcheck: no station on %s (try %d)",
				            ifname == "" ? "(no backhaul iface)" : ifname, tries));
		} else {
			let link = ifname != "" ?
				cmd_output(sprintf("iw dev %s link 2>/dev/null", ifname)) : "";
			let st = ifname != "" ?
				trim(cmd_output(sprintf("iw dev %s station dump 2>/dev/null", ifname))) : "";
			ok = index(link, "Connected to") >= 0 || st != "";
		}
	} else ok = true;
	// 关联成功后再验证数据面：SAP 必须从 CAP 网段拿到 DHCP 地址，
	// 否则现象就是「WDS 已连接但拿不到 IP」，需要在 60s 后降级。
	if (ok && role == "sap" && mode == "wds" &&
	    !backhaul_data_ok()) {
		log(sprintf("backhaul %s link up but lan has no usable CAP-subnet IP (try %d)",
			mode, tries));
		backhaul_recover_lan(mode, tries);
		ok = false;
	}
	if (ok) {
		state.bh_fail[mode] = 0;
		backhaul_caps_ok(mode);
		log(sprintf("backhaul selfcheck ok: %s", mode));
		push_event("backhaul_selfcheck", "", sprintf("%s ok", mode));
		// 无线回程通常晚于配对建立，配对后 8s×4 的 IP 刷新窗口可能已结束；
		// 链路真正可用后补一次探测，避免拓扑页一直显示子路由无 IP。
		if (role == "sap" && !state.bh_ip_refreshed) {
			state.bh_ip_refreshed = true;
			detect_self();
			send_hello();
			uloop.timer(8000, function() { detect_self(); send_hello(); });
			uloop.timer(16000, function() { detect_self(); send_hello(); });
		}
		if (role == "sap") {
			// 诊断：子路由自己在 br-lan 上有全局 IPv6，说明 CAP 的 RA 能穿过
			// WDS；否则问题在链路的组播，而不是终端。
			let a6 = cmd_output(sprintf("ip -6 addr show dev %s scope global 2>/dev/null",
			                            state.brdev));
			let m6 = match(a6, /inet6 ([0-9a-fA-F:\/]+)/);
			log(sprintf("backhaul: sap ipv6 on %s: %s", state.brdev,
			            m6 ? m6[1] : "none"));
		}
		return;
	}
	// mesh 接口迟迟建不出来说明驱动/固件不支持（如 ath11k+NSS 报 -95），
	// 20s 后提前判定失败；关联类超时则给到约 60s。
	let mesh_noiface = mode == "mesh" && ifname == "" && tries >= 4;
	if (!mesh_noiface && tries < 12) {
		uloop.timer(5000, function() {
			backhaul_selfcheck(mode, ver, role, tries + 1);
		});
		return;
	}
	// 第一次判定失败可能只是成员 AP 还没重连完（wifi reload 要 30s+），
	// 直接拉黑 WDS 会让页面显示 ✗、下次保存还会把隐藏 AP 拆掉。再等
	// 30s 跑满一轮才认定真的不可用。
	state.bh_fail[mode] = int(state.bh_fail[mode] ?? 0) + 1;
	if (state.bh_fail[mode] < 2) {
		log(sprintf("backhaul selfcheck failed once: %s, retry in 30s", mode));
		uloop.timer(30000, function() {
			backhaul_selfcheck(mode, ver, role, 0, force);
		});
		return;
	}
	let reason = sprintf("运行时自检失败（%s）", mode);
	backhaul_caps_mark(mode, reason);
	log("backhaul selfcheck failed: " + mode);
	push_event("backhaul_fallback", "",
		sprintf("%s failed: %s", mode, reason));
	// CAP 与 SAP 都本地切到下一个候选：SAP 拔掉网线后已失去 CAP 控制通道，
	// 只能自己完成降级，两端按同一优先顺序最终收敛到同一方式。
	let caps = backhaul_caps(false);
	let next = select_backhaul_mode(caps, "auto");
	// SAP 且当前没有网线：降到 wired_only 等于把唯一的回程彻底关掉——
	// 子路由会从网络上彻底消失，只能靠插回网线救回来。保留现在的
	// WDS 配置，交给 backhaul_link_sync 继续重关联、重试。
	if (role == "sap" && next == "wired_only" &&
	    bh_wired_port(bh_ifname_cached()) == null) {
		log("backhaul: keep wds config on sap, no wired uplink to fall back to");
		state.bh_fail[mode] = 0;
		backhaul_sta_reauth("");
		return;
	}
	if (next == mode || next == "wired_only") return;
	let bh = current_backhaul_cfg();
	bh.mode = "auto";
	bh.active_mode = next;
	bh.config_ver = (bh.config_ver ?? 0) + 1;
	apply_backhaul_local(bh, role);
	push_event("backhaul_apply", "",
		sprintf("fallback %s -> %s", mode, next));
	if (role == "cap")
		for (let mn, p in state.peers)
			if (p.authed) push_backhaul_to(mn);
};

// SAP 的有线/无线切换只改「WDS STA 口是否进桥」，不 reload 射频：
// 进桥 = 走无线回程；出桥 = 走网线（WDS 保持关联，只是不再承载数据）。
// 原来每次切换都 wifi reload，整块射频重启 30s+、WDS 重新关联 20~60s，
// 这正是「插网线后很久才切过去、切的过程中断网」的来源。
backhaul_sta_bridge = function(bridged) {
	if (state.cfg.role != "sap") return;
	let n = backhaul_ifname();
	if (n == "") return;
	// 上一次 ip 命令还没回来就不要再发一条，避免 master / nomaster 交错；
	// 3s 后失效，防止回调没触发时把后续切换一直挡住
	if (state.bh_pending == (bridged ? 1 : 0) &&
	    time() - (state.bh_pending_ts ?? 0) < 3)
		return;
	let memb = fs.access("/sys/class/net/" + state.brdev + "/brif/" + n) ? true : false;
	if (bridged == memb) return;
	state.bh_pending = bridged ? 1 : 0;
	state.bh_pending_ts = time();
	let done = function(res) {
		state.bh_pending = -1;
		log(sprintf("backhaul: wds sta %s rc=%s",
		            bridged ? "bridged" : "unbridged", res));
	};
	let ip = fs.access("/sbin/ip") ? "/sbin/ip"
	       : (fs.access("/usr/sbin/ip") ? "/usr/sbin/ip" : "");
	if (ip != "") {
		let argv = [ "link", "set", "dev", n ];
		if (bridged) { push(argv, "master"); push(argv, state.brdev); }
		else push(argv, "nomaster");
		uloop.process(ip, argv, null, done);
		return;
	}
	let brctl = fs.access("/sbin/brctl") ? "/sbin/brctl"
	          : (fs.access("/usr/sbin/brctl") ? "/usr/sbin/brctl" : "/sbin/brctl");
	uloop.process(brctl, [ bridged ? "addif" : "delif", state.brdev, n ], null, done);
};

// ------------------------------------------------- 回程链路快切（SAP）
// 设计要点（都是 12/12 现场日志里踩到的坑）：
//  1. 切换只做「WDS STA 口是否进桥」一条 ip 命令，不 reload 射频。
//  2. 网线在位时 STA 绝对不进桥 —— 两条路径同时通就是二层环路
//     （内核刷 "received packet on <sta> with own address as source address"，
//      NSS 回调被压制，整网瘫痪）。
//  3. 拔线后进桥前先确认 STA 真的关联着，进桥后 2s 内验证数据面；
//     不通立刻摘桥并重新关联。陈旧关联 + 进桥 = 环路 + 全网不通，
//     比「暂时没网」严重得多。
//  4. 1s 轮询 sysfs 的 carrier / 桥成员，插拔网线在 1~2s 内完成切换。
const LINK_PROBE_MS = 1000;      // 桥成员 + carrier 轮询间隔
const BH_VERIFY_MS = 2000;       // 进桥后多久验证数据面

function bh_sta_bridged(sta) {
	return fs.access(sprintf("/sys/class/net/%s/brif/%s", state.brdev, sta))
		? true : false;
}

function bh_carrier(port) {
	if (port == null || port == "") return "";
	try {
		return trim(fs.readfile(sprintf("/sys/class/net/%s/carrier", port)) ?? "");
	} catch (e) { return ""; }
}

function bh_is_wireless_port(name) {
	if (fs.access(sprintf("/sys/class/net/%s/wireless", name)) ||
	    fs.access(sprintf("/sys/class/net/%s/phy80211", name)))
		return true;
	return index(name, "phy") == 0 || index(name, "wl") == 0 ||
	       index(name, "vap") == 0;
}

// 桥里有 carrier 的物理口（回程 STA 自己除外）。只读 sysfs，不 fork。
function bh_phys_up(sta) {
	let now = time();
	let list = state._bh_ports;
	if (!list || now - list.ts > 5) {
		let names = [];
		for (let p in fs.glob(sprintf("/sys/class/net/%s/brif/*", state.brdev))) {
			let parts = split(p, "/");
			let n = parts[length(parts) - 1] ?? "";
			if (n != "") push(names, n);
		}
		list = { ts: now, names };
		state._bh_ports = list;
	}
	let out = [];
	for (let n in list.names) {
		if (n == sta) continue;
		if (bh_is_wireless_port(n)) continue;
		if (bh_carrier(n) == "1") push(out, n);
	}
	return out;
}

// 无线回程 STA 是否真的关联着（关联断了就桥进 br-lan 等于把广播灌进空气）。
// 1s 一次的 tick 会查这个，2s 内复用结果，避免每秒 fork 一次 iw。
function bh_sta_linked(sta) {
	let now = time();
	let c = state._bh_linked;
	if (c && c.sta == sta && now - c.ts <= 2) return c.ok;
	let s = cmd_output(sprintf("iw dev %s link 2>/dev/null", sta));
	let ok = index(s, "Connected to") >= 0;
	state._bh_linked = { sta: sta, ts: now, ok: ok };
	return ok;
}

// 数据面探针：br-lan 有地址时直接 ping CAP，1~2s 出结果。
// 返回 null 表示「无法验证」（br-lan 没地址或不知道 CAP 地址），
// 此时不能据此判定失败，交回给原有自检逻辑。
function bh_quick_ok() {
	let st = ubusc.call("network.interface.lan", "status") ?? {};
	let ip = st?.["ipv4-address"]?.[0]?.address ?? null;
	let cap = state.cfg.cap_ip != "" ? state.cfg.cap_ip : (state.cap_learned ?? "");
	if (!ip || cap == "") return null;
	// grep -c 无匹配时输出 "0"；命令本身失败时输出为空串，一律按失败处理
	let n = trim(cmd_output(sprintf(
		"ping -c 2 -W 1 %s 2>/dev/null | grep -c 'bytes from'", cap)));
	return match(n, /^[0-9]+$/) != null && int(n) > 0;
}

// 强制重新关联：WDS 的 4addr 对口是 hostapd 在「关联」时按站点建的，
// 对端重启/重载后本端可能还挂着一条陈旧关联（iw link 显示 Connected，
// 实际 4addr 口已经没了），只重新进桥是救不回来的。
backhaul_sta_reauth = function(sta) {
	if (sta == "") sta = backhaul_ifname();
	if (sta == "") return;
	let cli = "";
	for (let p in [ "/usr/sbin/wpa_cli", "/sbin/wpa_cli", "/usr/bin/wpa_cli" ])
		if (fs.access(p)) { cli = p; break; }
	if (cli != "") {
		uloop.process(cli, [ "-i", sta, "reassociate" ], null, function(r) {
			log("backhaul: wpa_cli reassociate rc=" + r);
		});
		return;
	}
	let iw = "";
	for (let p in [ "/sbin/iw", "/usr/sbin/iw", "/usr/bin/iw" ])
		if (fs.access(p)) { iw = p; break; }
	if (iw != "") {
		// 反认证后 wpa_supplicant 会自己重扫重连（默认 autoconnect）
		uloop.process(iw, [ "dev", sta, "disconnect" ], null, function(r) {
			log("backhaul: iw disconnect rc=" + r);
		});
	}
};

function bh_cfg_cached() {
	let now = time();
	let c = state._bh_cfg;
	if (c && now - c.ts <= 3) return c.cfg;
	let cfg = current_backhaul_cfg();
	state._bh_cfg = { ts: now, cfg };
	return cfg;
}

bh_ifname_cached = function() {
	let now = time();
	let c = state._bh_ifname;
	if (c && now - c.ts <= 3) return c.name;
	let n = backhaul_ifname();
	state._bh_ifname = { ts: now, name: n };
	return n;
};

// 有线判据。已知口只看 carrier（0 次 fork）；未知时才去 FDB 里找上级 MAC。
bh_wired_port = function(sta) {
	if (state.bh_wired_port) {
		if (bh_carrier(state.bh_wired_port) == "1") return state.bh_wired_port;
		log(sprintf("backhaul: wired port %s lost carrier",
		            state.bh_wired_port));
		// 记住这个口：同一个口「拔一下再插」是最常见的操作，可以直接用
		// carrier 认定，不用等 FDB 学到上级 MAC（省掉 1~2s）
		state.bh_wired_hint = state.bh_wired_port;
		state.bh_hint_ts = time();
		state.bh_wired_port = null;
		state.bh_wired_last = 0;
	}
	let up = bh_phys_up(sta);
	if (length(up) == 0) return null;
	if (state.bh_wired_hint != null && length(up) == 1 &&
	    up[0] == state.bh_wired_hint &&
	    time() - (state.bh_hint_ts ?? 0) < 600) {
		state.bh_wired_port = state.bh_wired_hint;
		log(sprintf("backhaul: wired port %s replugged, confirmed by carrier",
		            state.bh_wired_port));
		return state.bh_wired_port;
	}
	let now = time();
	if (now - (state.bh_probe_ts ?? 0) < 2) return null;
	state.bh_probe_ts = now;
	// 刚插线时 FDB 常常是空的：上一拍先 ping 一下 CAP 制造流量，
	// 这一拍再查 FDB 就能学到上级 MAC（异步，不阻塞事件循环）
	let cap = state.cfg.cap_ip != "" ? state.cfg.cap_ip : (state.cap_learned ?? "");
	if (cap != "" && now - (state.bh_learn_ts ?? 0) >= 2) {
		state.bh_learn_ts = now;
		uloop.process("/bin/ping", [ "-c", "1", "-W", "1", cap ], null,
			function() {});
	}
	let p = ethernet_uplink_port();
	if (p != null) {
		state.bh_wired_port = p;
		log(sprintf("backhaul: wired uplink confirmed on %s", p));
	}
	return p;
};

// 进桥后验证：通了才算切换完成；不通立刻摘桥（断开环路）再重新关联。
// 任何一次「桥着但不同」的窗口都会全网广播风暴，所以这个超时给得很短。
function bh_verify(sta) {
	if (state.bh_verify_busy) return;
	state.bh_verify_busy = true;
	uloop.timer(BH_VERIFY_MS, function() {
		state.bh_verify_busy = false;
		if (state.cfg.role != "sap") return;
		if (!bh_sta_bridged(sta)) return;        // 期间已按有线判据切走
		let r = bh_quick_ok();
		if (r == null) {
			// 无法验证（br-lan 没地址）：保持现状，交给 backhaul_selfcheck
			state.bh_mode = "wds";
			log("backhaul: cannot verify wireless link (no lan ip), keep bridged");
			return;
		}
		if (r) {
			let was = state.bh_mode;
			state.bh_mode = "wds";
			state.bh_tries = 0;
			state.bh_cd = 20;
			state.bh_unknown = null;
			log("backhaul: wireless backhaul verified");
			// 只有真的从「有线/未知」切过来才报事件，避免每次重载后
			// 重新验证都刷一条「拔线」记录
			if (was != "wds" && length(bh_phys_up(sta)) == 0)
				push_event("backhaul_link", "",
					"cable removed, wds sta joins bridge");
			return;
		}
		log("backhaul: bridged but no traffic, unbridge and re-associate");
		backhaul_sta_bridge(false);
		state.bh_mode = "down";
		state.bh_tries = int(state.bh_tries ?? 0) + 1;
		state.bh_cooldown = time();
		state.bh_cd = min(300, int(state.bh_cd ?? 20) * 2);
		backhaul_sta_reauth(sta);
	});
}

// 唯一的状态机入口：有线在位 → 摘桥；没有有线 → 关联确认后进桥并验证。
function backhaul_link_sync(why) {
	if (state.cfg.role != "sap") return;
	let bh = bh_cfg_cached();
	if (!bh.enabled) return;
	if (bh.active_mode == "wired_only" || bh.active_mode == "") return;
	let sta = bh_ifname_cached();
	if (sta == "" || !fs.access("/sys/class/net/" + sta)) return;
	let bridged = bh_sta_bridged(sta);
	let wired = bh_wired_port(sta);

	if (wired != null) {
		state.bh_wired_last = time();
		state.bh_tries = 0;
		state.bh_cooldown = 0;
		state.bh_cd = 20;
		state.bh_unknown = null;
		// netifd 在 vif 重建时会按 network=lan 把 STA 直接桥回去，
		// 网线在位时必须马上摘（原来要等 10s 的 tick，就是 10~15s 的环路窗口）
		if (bridged)
			backhaul_sta_bridge(false);
		if (state.bh_mode != "wired") {
			state.bh_mode = "wired";
			push_event("backhaul_link", "",
				sprintf("wired uplink detected on %s, wds sta leaves bridge",
				        wired));
		}
		return;
	}

	if (bridged) {
		if (state.bh_mode != "wds") bh_verify(sta);
		return;
	}

	// 没有网线，STA 也不在桥里：准备切到无线
	if (time() - (state.bh_switch_ts ?? 0) < 3) return;
	if (time() - (state.bh_cooldown ?? 0) < int(state.bh_cd ?? 20)) {
		if (time() - (state.bh_reauth_ts ?? 0) > 10) {
			state.bh_reauth_ts = time();
			backhaul_sta_reauth(sta);
		}
		return;
	}
	// 桥里还有物理口有 carrier、但还没确认是不是上级：先观测一小会儿
	// 再进桥。开机/重载后 FDB 是空的，这时候贸然进桥如果其实有线在位
	// 就是环路；这段时间里每 2s 会 ping 一次 CAP 把 FDB 学出来。
	if (length(bh_phys_up(sta)) > 0) {
		if (state.bh_unknown == null) state.bh_unknown = time();
		// 3s 够探两轮（每 2s 一次 ping + FDB），又不至于让「插了个电脑到
		// LAN 口」这种误判把无线回程停太久
		if (time() - state.bh_unknown < 3) return;
	} else {
		state.bh_unknown = null;
	}
	if (!bh_sta_linked(sta)) {
		if (time() - (state.bh_reauth_ts ?? 0) > 8) {
			state.bh_reauth_ts = time();
			backhaul_sta_reauth(sta);
			log("backhaul: wds sta not associated, re-associating (" + why + ")");
		}
		return;
	}
	state.bh_switch_ts = time();
	log(sprintf("backhaul: bridging wds sta (%s)", why));
	backhaul_sta_bridge(true);
	state.bh_ip_refreshed = false;
	bh_verify(sta);
}

// reload 之后 netifd 会把 STA 重新桥回去，这里连打几拍快速纠正，
// 之后由 backhaul_link_tick 兜底。
backhaul_after_apply = function(role) {
	if (role != "sap") return;
	for (let d in [ 300, 800, 1500, 2500, 4000, 6000 ])
		uloop.timer(d, function() { backhaul_link_sync("reload"); });
};

// 1s 轮询：只读 sysfs，稳态下不 fork 任何命令。
function backhaul_link_tick() {
	if (state.cfg.role != "sap") return;
	// 有线口集合变化（插/拔）立刻重新判定，不等 2s 的探测节流
	let sta = bh_ifname_cached();
	if (sta == "") return;
	let key = join(",", bh_phys_up(sta));
	if (key != state._bh_phys_key) {
		state._bh_phys_key = key;
		state.bh_probe_ts = 0;
		// 正在走无线回程时，物理口突然上来一条线：先摘桥再验证，
		// 宁可断 1~2s，也不要让两条路径同时通（那就是广播风暴）
		if (key != "" && state.bh_mode == "wds" && bh_sta_bridged(sta)) {
			log("backhaul: physical port came up while on wireless, unbridge first");
			backhaul_sta_bridge(false);
			state.bh_mode = "probe";
			state.bh_cooldown = 0;
			state.bh_cd = 20;
			uloop.timer(2500, function() { backhaul_link_sync("probe"); });
		}
	}
	backhaul_link_sync("tick");
}

// SAP 侧：有线/无线回程互斥。网线在位时 STA 不承载数据（保持关联，
// 不进桥），拔线后自动进桥；切换由 backhaul_link_sync 做，这里只做
// 10s 周期的兜底与自检。
function backhaul_tick() {
	let bh = current_backhaul_cfg();
	if (!bh.enabled) return;
	// 任何 network/wifi reload 之后桥端口都会重新生成，这里兜底复位
	backhaul_hairpin_off();
	backhaul_ipv6_tune(bh.enabled && bh.active_mode == "wds");
	if (state.cfg.role == "cap") {
		// 成员 AP 全部离线或都走有线时，CAP 的无线回程可能已经失效
		// （例如成员拔线后无线方式起不来）。定期强制自检，让两端按
		// 同一优先顺序一起降到下一个候选。
		let m = bh.active_mode;
		if (m == "" || m == "wired_only") return;
		let wireless_peer = false, recently_lost = false;
		for (let mn, p in state.peers) {
			if (p.authed) {
				if ((p.info?.uplink?.type ?? "") != "wired") wireless_peer = true;
			} else if (p.last_seen && time() - p.last_seen < 300) {
				// 刚掉线的成员：可能是拔线后无线回程没起来，需要验证
				recently_lost = true;
			}
		}
		if (wireless_peer || !recently_lost) return;
		if (state.backhaul_check_ts && time() - state.backhaul_check_ts < 90) return;
		state.backhaul_check_ts = time();
		backhaul_selfcheck(m, bh.config_ver, "cap", 0, true);
		return;
	}
	if (state.cfg.role != "sap") return;
	let cur = uci.cursor();
	cur.load("wireless");
	if (cur.get("wireless", BACKHAUL_SECTION) == null) return;
	let sta = backhaul_ifname();
	if (sta == "") return;   // 接口由 apply 创建，这里不反复 reload
	// 上联口保持 enabled：有线/无线只切换它是否进桥，切换本身不再 reload
	let dnow = cur.get("wireless", BACKHAUL_SECTION, "disabled") ?? "0";
	if (dnow != "0") {
		cur.set("wireless", BACKHAUL_SECTION, "disabled", "0");
		cur.commit("wireless");
		state._bh_ifname = null;
	}
	backhaul_link_sync("tick10");
}


// --------------------------------------------------------------- prechecks
function ssid_groups() {
	let groups = {};
	let self_mn = macnorm(state.self.mac);
	for (let w in wifi_ifaces()) {
		let g = groups[w.ssid] ??= { ssid: w.ssid, aps: {}, encs: {}, bands: {} };
		g.aps[self_mn] = true;
		g.encs[self_mn] = w.encryption;
		g.bands[w.band] = true;
	}
	for (let mn, p in state.peers) {
		for (let w in p.info?.wifi ?? []) {
			let g = groups[w.ssid] ??= { ssid: w.ssid, aps: {}, encs: {}, bands: {} };
			g.aps[mn] = true;
			g.encs[mn] = w.encryption;
			g.bands[w.band] = true;
		}
	}
	let out = [];
	for (let ssid, g in groups) {
		let encset = {};
		for (let mn, e in g.encs) encset[e] = true;
		let enc_list = keys(encset);
		let enc_ok = true;
		for (let e in enc_list)
			if (index(e, "psk") < 0 && index(e, "sae") < 0) enc_ok = false;
		push(out, {
			ssid, ap_count: length(keys(g.aps)),
			bands: keys(g.bands), encryptions: enc_list,
			consistent: length(enc_list) == 1,
			enc_ok,
		});
	}
	return out;
}

// 全网络 AP 概览：CAP 汇总后下发给 SAP，子 AP 的“开启前检查”与主 AP 保持一致
function ap_overview() {
	let self_mn = macnorm(state.self.mac);
	let aps = [ {
		id: self_mn, name: state.self.name, role: state.cfg.role,
		ip: state.self.ip, online: true, self: true,
		ssids: map(wifi_ifaces(), function(w) { return w.ssid; }),
		// 本机实际落盘的 K/V/R，便于主 AP 与子 AP 看到一致的生效状态
		kvr: applied_kvr(current_roam_cfg().ssids),
	} ];
	for (let mn, p in state.peers) {
		let list = [];
		for (let w in p.info?.wifi ?? [])
			if (index(list, w.ssid) < 0) push(list, w.ssid);
		push(aps, {
			id: mn, name: p.info?.name ?? p.name ?? maccolon(mn),
			role: p.info?.role ?? p.role ?? "sap",
			ip: p.info?.ip ?? p.ip, online: !!p.authed, self: false,
			ssids: list,
			kvr: p.kvr ?? null,
		});
	}
	return { groups: ssid_groups(), aps };
}

function precheck() {
	let checks = [];

	// apk (24.10+) / opkg (legacy) 双栈检测
	let wp = "";
	if (fs.access("/usr/bin/apk") || fs.access("/sbin/apk"))
		wp = trim(cmd_output("apk list --installed 2>/dev/null | awk '{print $1}' | grep -E '^wpad' | head -1"));
	if (wp == "")
		wp = trim(cmd_output("opkg list-installed 2>/dev/null | grep -E '^wpad' | head -1"));
	push(checks, { id: "wpad", ok: wp != "" && index(wp, "basic") < 0,
		info: wp != "" ? wp : "none" });

	// SAP 用 CAP 下发的全网络概览，避免子 AP 只看到本机接口导致计数/状态不一致
	let overview = (state.cfg.role == "sap" && state.roster?.aps) ? state.roster
	                                                               : ap_overview();
	let groups = overview.groups;
	let n_multi = 0;
	for (let g in groups) if (g.ap_count >= 2) n_multi++;
	push(checks, { id: "ssid_group", ok: n_multi > 0,
		info: sprintf("%d", n_multi) });

	for (let g in groups) {
		push(checks, { id: "enc_consistent", ok: g.consistent,
			info: sprintf("%s: %s", g.ssid, join(",", g.encryptions)) });
		push(checks, { id: "enc_allowed", ok: g.enc_ok,
			info: sprintf("%s: %s", g.ssid, join(",", g.encryptions)) });
	}
	push(checks, { id: "role", ok: state.cfg.role == "cap", info: state.cfg.role });

	// 回程方式与本机能力/接口组合是否匹配
	let bhc = current_backhaul_cfg();
	if (bhc.enabled) {
		let bcaps = backhaul_caps(false);
		let bmode = bhc.mode == "auto"
			? (select_backhaul_mode(bcaps, "auto") ?? "wired_only")
			: bhc.mode;
		let bcp = bmode != "wired_only" && bcaps.caps[bmode];
		push(checks, { id: "backhaul_mode", ok: bmode != "wired_only" && !!bcp && bcp.ok,
			info: sprintf("%s — %s", bmode, bcp ? bcp.reason : "未检测到无线网卡") });
		if (bmode == "mesh") {
			let ch = bhc.channel;
			let diff = false;
			for (let mn, p in state.peers)
				if (p.authed && p.info?.bh_channel && ch != "" &&
				    ("" + p.info.bh_channel) != ch)
					diff = true;
			push(checks, { id: "backhaul_channel", ok: !diff,
				info: ch != "" ? ch : "auto" });
		}
	}

	// 成员 AP 概览：让"开启前检查"能直接看出子路由上报的 SSID/频段是否正确，
	// 而不是只显示一个汇总计数
	// self 标记必须按本机 MAC 重新计算：CAP 下发的 roster 里 "self" 指 CAP 自己
	let self_mn = macnorm(state.self.mac);
	let aps = [];
	for (let a in overview.aps) {
		push(aps, {
			id: a.id, name: a.name, role: a.role, ip: a.ip,
			online: a.online, self: a.id == self_mn, ssids: a.ssids,
			kvr: a.kvr ?? null,
		});
	}
	return { checks, groups, role: state.cfg.role, aps };
}

// ------------------------------------------------------- SAP -> CAP uplink
// 必须定义在 sap_rx 之前：ucode 单遍编译，函数体内的前向引用只会在
// 真正执行到该分支时报 access to undeclared variable（这里是一处回调）。
function sap_disconnect() {
	let link = state.link;
	if (!link) return;
	log("link to CAP closed");
	try { link.chan.disconnect(); } catch (e) {}
	try { link.sock.close(); } catch (e) {}
	if (link.cap_mac && state.peers[link.cap_mac])
		state.peers[link.cap_mac].authed = false;
	state.link = null;
}

function sap_rx(req) {
	let link = state.link;
	if (!link || !link.chan) return 0;

	if (!link.authed) {
		if (req.type == "hello") {
			link.cap_mac = macnorm(req.args?.mac ?? "");
			let digest = sha256(state.cfg.token + ":" + (req.args?.nonce ?? ""));
			link.chan.defer({
				method: "auth",
				data: {
					mac: state.self.mac, role: state.cfg.role,
					name: state.self.name, digest,
					alias_ver: state.aliases.ver,
					roam_ver: state.roam_ver_applied,
					roam_sig: roam_sig(current_roam_cfg()),
					backhaul_ver: state.backhaul_ver_applied,
					guest_ver: guest_cfg().ver,
				},
				data_cb: function(m) {
					if (m?.ok) {
						link.authed = true;
						link.last_pong = time();
						state.net_names = m.names ?? {};
						if (m.roster) state.roster = m.roster;
						if (m.last_apply) state.cap_last_apply = m.last_apply;
						if (m.last_backhaul) state.cap_last_backhaul = m.last_backhaul;
						// 让 SAP 侧 status/peers_online 反映 CAP 在线
						if (link.cap_mac) {
							let cp = state.peers[link.cap_mac] ??= { clients: {} };
							cp.authed = true;
							// 记录 CAP 的角色信息：ethernet_uplink_port()
							// 依赖 peers[cap].info.role 检测有线回程/防环路
							if (m.info) cp.info = m.info;
							else if (!cp.info) cp.info = { role: "cap" };
						}
						push_event("cap_connected", "", state.cfg.cap_ip);
						log("link to CAP established");
						sap_report();
						// 重连时兜底检查中继 AP 模式（旧配对/升级场景）
						uloop.timer(2000, sap_relay_ensure);
					} else if (m?.error == "revoked") {
						// 主路由已删除本机：立即退出组网并恢复接口，
						// 不用等下一次 leave 广播
						log("CAP removed this AP (revoked)");
						uloop.timer(100, function() { sap_leave_network(true); });
					} else {
						log("CAP auth rejected");
						link.chan.disconnect();
					}
				},
				// cb 为 complete 回调（成功也触发），仅 rc != 0 表示失败/超时
				cb: function(rc) {
					if (rc != 0 && state.link == link) {
						log("CAP auth request failed");
						sap_disconnect();
					}
				},
			});
		}
		return 0;
	}

	switch (req.type) {
	case "push_roam_config": {
		let r = apply_roam_local(req.args.roam, req.args.members ?? []);
		apply_neighbors(req.args.neighbors ?? []);
		req.reply({ ok: r.ok, ver: r.ver,
		            kvr: applied_kvr(req.args.roam?.ssids ?? []) });
		break;
	}
	case "push_neighbors": {
		apply_neighbors(req.args.neighbors ?? []);
		req.reply({ ok: true });
		break;
	}
	case "set_hostname": {
		// CAP 在拓扑页改了本机名称：同步为系统主机名
		req.reply({ ok: hostname_apply(req.args.name ?? "") });
		break;
	}
	case "push_aliases": {
		let a = req.args.aliases;
		if (a && (a.ver ?? 0) > state.aliases.ver) {
			state.aliases = a;
			state.aliases.groups ??= {};
			state.aliases.redirect ??= {};
			state.aliases.isolated ??= {};
			state.aliases.pin ??= {};
			device_reindex();
			alias_save();
		}
		req.reply({ ok: true, ver: state.aliases.ver });
		break;
	}
	case "push_backhaul_config": {
		let r = apply_backhaul_local(req.args.backhaul ?? {}, "sap");
		req.reply({ ok: r.ok, ver: r.ver, error: r.error });
		break;
	}
	case "push_wifi_config": {
		// CAP 下发的前台 SSID/密码：SAP 按频段改写本地 wireless 并重启无线
		let ssids = [];
		let bad = false;
		for (let it in (req.args.ssids ?? [])) {
			let ssid = trim(it.ssid ?? "");
			let key = it.key ?? "";
			if (length(ssid) < 1 || length(ssid) > 32) bad = true;
			if (key != "" && (length(key) < 8 || length(key) > 64)) bad = true;
			push(ssids, { band: it.band ?? "?", ssid: ssid, key: key });
		}
		let r = { ok: false, error: "ssid_invalid" };
		if (!bad && length(ssids) > 0) {
			let pairs = [];
			for (let it in wifi_summary().ifaces) {
				for (let s in ssids)
					if (s.band == it.band) push(pairs, { old: it.ssid, new: s.ssid });
			}
			roam_rename_ssids(pairs);
			r = apply_wifi_local(ssids);
		}
		req.reply({ ok: r.ok, error: r.error });
		break;
	}
	case "push_guest_config": {
		// CAP 下发的访客网络配置：SAP 本地落盘并重建访客子网
		let g = req.args.guest ?? {};
		if (!guest_save_local(g)) {
			req.reply({ ok: false, error: "invalid" });
			break;
		}
		let r = apply_guest_local(guest_cfg());
		req.reply({ ok: r.ok, error: r.error });
		break;
	}
	case "push_offload": {
		// CAP 广播下来的 flow offload 开关：SAP 本地落盘并重建自己的 flowtable
		let on = req.args.enabled ? true : false;
		req.reply({ ok: offload_apply(on), enabled: on });
		break;
	}
	case "get_client_detail": {
		let mn = macnorm(req.args.mac);
		let c = local_clients()[mn];
		if (c)
			req.reply({ ok: true, client: client_node(mn, c, macnorm(state.self.mac)) });
		else
			req.reply({ ok: false });
		break;
	}
	case "get_topology":
		req.reply(build_topology());
		break;
	case "leave":
		req.reply({ ok: true });
		uloop.timer(300, sap_leave_network);
		break;
	}
	return 0;
}

// 子AP 退出组网：清掉本地漫游配置并回到未组网状态。
// CAP 重置角色时也会通过 UDP 广播触发，leave 帧丢失也能跟随退出。
sap_leave_network = function(force) {
	if (state.cfg.role != "sap") return false;
	// 刚配对完成的 30s 内忽略退出：此时子路由正在切中继模式、重启无线，
	// 会短暂收不到 CAP 的 hello，旧逻辑会把它当成「主路由被重置」立刻退网，
	// 于是「加上了又掉了，还得重新加」。真正被删除时 CAP 会回 revoked，
	// 那条路径带 force，不受这里的保护影响。
	if (!force && state.paired_ts && time() - state.paired_ts < 30) {
		log("ignore leave right after pairing");
		return false;
	}
	state.role_ready = false;
	// 主路由重置角色/删除本子路由时，关闭中继 AP 模式并恢复配对前接口；
	// 普通断链不会走到这里，中继 AP 模式保持不变
	relay_mode_restore();
	sap_backhaul_clear();
	push_event("unpaired", "", "");
	apply_roam_local({ enabled: false, ssids: [], config_ver: 0 }, []);
	state.cfg.role = "unconfigured";
	state.cfg.token = "";
	state.cfg.cap_ip = "";
	save_config();
	apply_role_change();
	return true;
};

function sap_connect(cap_ip) {
	sap_disconnect();
	let addr = socket.sockaddr({ address: cap_ip, port: TCP_PORT });
	if (!addr) return;
	let sock = socket.create(socket.AF_INET,
		socket.SOCK_STREAM | socket.SOCK_NONBLOCK, 0);
	if (!sock) return;
	sock.connect(addr); // nonblocking: completes via channel machinery
	let link = { sock, authed: false, ts: time(), last_pong: time() };
	link.chan = libubus.open_channel(sock, sap_rx, sap_disconnect);
	state.link = link;
	log(sprintf("connecting to CAP %s", cap_ip));
}

// 中继/AP 模式切换后 DHCP 租约可能晚于定时器到达：多探测几次本机
// 地址并重新广播 hello，让 CAP 拓扑及时显示新的管理 IP。
function sap_self_refresh(tries) {
	if (state.cfg.role != "sap") return;
	detect_self();
	send_hello();
	if (tries > 0)
		uloop.timer(8000, function() { sap_self_refresh(tries - 1); });
}

function sap_tick() {
	if (state.cfg.role != "sap") return;
	if (state.link?.authed) {
		// 心跳看门狗：ucode 通道可能感知不到对端死亡（CLOSE_WAIT 半开），
		// 以 report_status 回执刷新 last_pong，超时主动断开重连
		if (time() - (state.link.last_pong ?? state.link.ts) > 45) {
			log("CAP link timeout, reconnecting");
			sap_disconnect();
		} else {
			return;
		}
	}
	let cap = state.cfg.cap_ip != "" ? state.cfg.cap_ip : state.cap_learned;
	if (cap) sap_connect(cap);
}

sap_report = function() {
	if (state.cfg.role != "sap" || !state.link?.authed) return;
	let clients = local_clients();
	if (state.prev_clients != null)
		diff_events(state.prev_clients, clients, state.self.name);
	state.prev_clients = clients;
	let link = state.link;
	try {
		link.chan.defer({
			method: "report_status",
			data: {
				info: self_info(),
				clients,
				alias_ver: state.aliases.ver,
				roam_ver: state.roam_ver_applied,
				roam_sig: roam_sig(current_roam_cfg()),
				backhaul_ver: state.backhaul_ver_applied,
				guest_ver: guest_cfg().ver,
				// 本机落盘的 K/V/R 生效状态，CAP 汇总后展示给用户
				kvr: applied_kvr(current_roam_cfg().ssids),
			},
			data_cb: function(m) {
				link.last_pong = time();
				if (m?.names) state.net_names = m.names;
				if (m?.roster) state.roster = m.roster;
				if (m?.last_apply) state.cap_last_apply = m.last_apply;
				if (m?.last_backhaul) state.cap_last_backhaul = m.last_backhaul;
			},
			cb: function(rc) {
				// complete 回调：rc == 0 为成功，仅失败/超时才断开重连
				if (rc != 0) {
					log("CAP link report failed");
					if (state.link == link) sap_disconnect();
				}
			},
		});
	} catch (e) {
		log("CAP link report error");
		if (state.link == link) sap_disconnect();
	}
};

conn_close = function(conn) {
	if (conn.closed) return;
	conn.closed = true;
	if (conn.id != null) delete state.conns[conn.id];
	if (conn.chan) { try { conn.chan.disconnect(); } catch (e) {} }
	if (conn.sock) { try { conn.sock.close(); } catch (e) {} }
	if (conn.mac) {
		let mn = macnorm(conn.mac);
		let p = state.peers[mn];
		if (p && p.conn == conn) {
			p.conn = null;
			p.chan = null;
			p.authed = false;
			peer_push_reset(p);
			for (let l in [ state.last_apply, state.last_backhaul,
			                state.last_wifi, state.last_guest, state.last_offload ])
				pending_result_fail(mn, l);
		}
	}
};

function srv_rx(conn, req) {
	let args = req.args ?? {};

	if (!conn.authed) {
		if (req.type == "join" && state.cfg.role == "unconfigured") {
			// pairing: CAP pushes credentials to an unconfigured device
			if (args.nonce_echo != state.self.nonce || !args.token) {
				req.reply({ ok: false, error: "bad_nonce" });
				return 0;
			}
			state.role_ready = false;
			state.cfg.token = args.token;
			state.cfg.cap_ip = args.cap_ip ?? "";
			state.cfg.role = "sap";
			state.paired_ts = time();
			save_config();
			req.reply({ ok: true });
			push_event("paired", "", args.cap_ip ?? "");
			// 配对成为 SAP 后同样补齐运行态初始化，无需重启守护进程
			uloop.timer(300, apply_role_change);
			if (args.relay_ap) {
				// 等 join 回执发出后再切网络模式；切换会短时断开连接，
				// 子AP 会按 sap_tick 自动重连
				uloop.timer(1500, relay_mode_apply);
				uloop.timer(8000, function() { sap_self_refresh(3); });
			}
			return 0;
		}
		if (req.type == "auth") {
			let expect = sha256(state.cfg.token + ":" + conn.nonce);
			if (state.cfg.token == "" || args.digest != expect) {
				req.reply({ ok: false, error: "auth" });
				conn_close(conn);
				return 0;
			}
			let mn = macnorm(args.mac);
			// 已被主路由删除的子AP：拒绝重新认证，让它回到未组网状态。
			// 先让回执写出去再断开，避免子AP只看到断链而不知道原因。
			if (state.revoked[mn]) {
				req.reply({ ok: false, error: "revoked" });
				uloop.timer(300, function() { conn_close(conn); });
				return 0;
			}
			conn.authed = true;
			conn.mac = uc(args.mac ?? "");
			conn.name = args.name;
			let p = state.peers[mn] ??= { clients: null }; // null = 未收过 report，首轮 diff 抑制
			// 同一成员用新连接重新认证时，旧连接可能还是半开的（对端重启/重载
			// 后没有发出 FIN/RST）。直接覆盖 p.conn 的话，旧连接此后没有任何人去
			// 关闭，每次重连都会多占一个描述符，长期运行可能耗尽。
			if (p.conn && p.conn != conn) {
				let old = p.conn;
				p.conn = null;
				conn_close(old);
			}
			p.mac = conn.mac;
			if (args.name) p.name = args.name;
			p.authed = true;
			p.last_seen = time();
			p.chan = conn.chan;   // 存 channel 本体，conn 仅用于关闭时清理
			p.conn = conn;
			push_event("ap_online", conn.mac, conn.name ?? "");
			req.reply({
				ok: true, role: state.cfg.role,
				// 让 SAP 侧拿到 CAP 的 self_info（role=cap），
				// 用于有线回程检测和防环路
				info: state.cfg.role == "cap" ? self_info() : null,
				alias_ver: state.aliases.ver,
				roam_ver: current_roam_cfg().config_ver,
				backhaul_ver: current_backhaul_cfg().config_ver,
				// CAP 的 DHCP 租约表：SAP 无 DHCP，借此在子 AP 拓扑显示主机名
				names: state.cfg.role == "cap" ? client_names() : {},
				// 全网络 AP/SSID 概览：子 AP 的开启前检查与主 AP 保持一致
				roster: state.cfg.role == "cap" ? ap_overview() : null,
				// 应用结果同步：子 AP 页面展示与主 AP 相同的漫游/回程结果表
				last_apply: state.cfg.role == "cap" ? state.last_apply : null,
				last_backhaul: state.cfg.role == "cap" ? state.last_backhaul : null,
			});
			if ((args.alias_ver ?? 0) < state.aliases.ver)
				push_aliases_to(mn);
			let roam = current_roam_cfg();
			let rsig = roam_sig(roam);
			// ver 落后或内容签名不一致都重新下发：后者用于修复历史遗留的
			// SAP 本地配置与主 AP 不一致（例如只同步了 enabled/ver）
			if (state.cfg.role == "cap" &&
			    ((args.roam_ver ?? -1) < roam.config_ver ||
			     (args.roam_sig && args.roam_sig != rsig)))
				push_roam_to(mn);
			let bh = current_backhaul_cfg();
			if (state.cfg.role == "cap" && bh.enabled &&
			    (args.backhaul_ver ?? -1) < bh.config_ver)
				push_backhaul_to(mn);
			/* 访客配置也要在这里补发：只在保存那一刻推送的话，
			   子 AP 重连后仍会保留本地旧配置（旧密码/旧限速） */
			let ga = guest_cfg();
			if (state.cfg.role == "cap" && (args.guest_ver ?? -1) < ga.ver)
				push_guest_to(mn, ga);
			if (state.cfg.role == "cap")
				push_offload_to(mn);
			// 重连的子 AP 补齐 802.11k 邻居列表（配置版本没变也可能缺失）
			if (state.cfg.role == "cap" && current_roam_cfg().enabled)
				push_neighbors_to(mn);
			// 拓扑页设置过的名称同时作为该 AP 的主机名，重连时补下发
			let al_nm = state.aliases.map[mn]?.name;
			if (state.cfg.role == "cap" && al_nm)
				push_hostname_to(mn, al_nm);
			if (state.cfg.role == "cap") {
				let bhc = current_backhaul_cfg();
				if (bhc.enabled && bhc.active_mode &&
				    bhc.active_mode != "wired_only")
					uloop.timer(8000, function() {
						backhaul_selfcheck(bhc.active_mode,
							bhc.config_ver, "cap", 0);
					});
			}
			return 0;
		}
		return 0;
	}

	// authed dispatch
	let mn = macnorm(conn.mac);
	switch (req.type) {
	case "report_status": {
		let p = state.peers[mn] ??= { clients: null };
		let prev = p.clients;
		p.info = args.info;
		// 设备已成为成员：清掉配对前遗留的「新设备」条目。中继 AP 模式切换
		// 后接口 MAC 可能变化，旧条目会以另一个 MAC 继续留在发现列表里。
		delete state.discovered[mn];
		for (let fm in keys(p.info?.ifaces ?? {}))
			delete state.discovered[fm];
		// 成员集合变化会影响全网邻居报告，去抖后统一下发
		schedule_neighbor_sync();
		// 新配对/恢复出厂的子 AP 若没有统一 SSID（或 AP 口被禁用），补发一次；
		// 限频并限制次数，避免对无法应用的设备反复重启无线
		if (state.cfg.role == "cap") {
			if (wifi_ssid_mismatch(p.info?.wifi_all)) {
				if (int(p.wifi_sync_tries ?? 0) < 3 &&
				    time() - (p.wifi_sync_ts ?? 0) >= 300) {
					p.wifi_sync_ts = time();
					p.wifi_sync_tries = int(p.wifi_sync_tries ?? 0) + 1;
					push_wifi_to(mn, wifi_push_list());
				}
			} else {
				p.wifi_sync_tries = 0;
			}
		}
		p.clients = args.clients ?? {};
		p.alias_ver = args.alias_ver ?? 0;
		p.roam_ver = args.roam_ver ?? 0;
		p.roam_sig = args.roam_sig ?? "";
		p.backhaul_ver = args.backhaul_ver ?? 0;
		p.guest_ver = args.guest_ver ?? 0;
		p.kvr = args.kvr ?? null;
		p.last_seen = time();
		if (prev != null) // 首轮 report 不产 join/leave 事件
			diff_events(prev, p.clients, p.info?.name ?? conn.name ?? mn);
		owner_events(local_clients()); // SAP 终端表更新后立即重算归属（含跨 AP 迁移）
		if (p.alias_ver < state.aliases.ver)
			push_aliases_to(mn);
		let roam = current_roam_cfg();
		if (p.roam_ver < roam.config_ver ||
		    (p.roam_sig != "" && p.roam_sig != roam_sig(roam)))
			push_roam_to(mn);
		let bh = current_backhaul_cfg();
		if (bh.enabled && p.backhaul_ver < bh.config_ver)
			push_backhaul_to(mn);
		let ga = guest_cfg();
		if (state.cfg.role == "cap" && p.guest_ver < ga.ver)
			push_guest_to(mn, ga);
		req.reply({ ok: true, alias_ver: state.aliases.ver,
		            roam_ver: roam.config_ver, backhaul_ver: bh.config_ver,
		            names: state.cfg.role == "cap" ? client_names() : {},
		            roster: state.cfg.role == "cap" ? ap_overview() : null,
		            last_apply: state.cfg.role == "cap" ? state.last_apply : null,
		            last_backhaul: state.cfg.role == "cap" ? state.last_backhaul : null });
		break;
	}
	case "report_event":
		push_event(args.etype ?? "peer_event", args.mac ?? "", args.info ?? "", args.name ?? "");
		req.reply({ ok: true });
		break;
	case "get_topology":
		req.reply(build_topology());
		break;
	case "get_client_detail": {
		let cmn = macnorm(args.mac);
		let c = local_clients()[cmn];
		if (c)
			req.reply({ ok: true, client: client_node(cmn, c, mn) });
		else
			req.reply({ ok: false });
		break;
	}
	case "alias_update":
		if (state.cfg.role == "cap" &&
		    alias_apply(args.mac, args.name, args.icon, args.note)) {
			alias_broadcast();
			req.reply({ ok: true, ver: state.aliases.ver });
		} else {
			req.reply({ ok: false });
		}
		break;
	case "pin_update": {
		if (state.cfg.role != "cap") { req.reply({ ok: false }); break; }
		let r = pin_apply(args.mac, args.ap ?? "");
		if (r.ok) alias_broadcast();
		req.reply(r);
		break;
	}
	default:
		req.reply({ ok: false, error: "unknown_method" });
	}
	return 0;
}

function srv_accept() {
	while (true) {
		let addr = {};
		let cs = tcp_srv.accept(addr);
		if (!cs) break;
		let conn = { sock: cs, authed: false, nonce: randhex(16), id: ++conn_seq };
		conn.chan = libubus.open_channel(
			cs,
			function(req) { return srv_rx(conn, req); },
			function() { conn_close(conn); });
		state.conns[conn.id] = conn;
		// 这个端口对整个二层开放，且原来对「连上但不认证」的连接没有任何
		// 回收：扫描器 / 异常客户端反复建连会一直占着描述符和内存。
		let unauth = 0;
		for (let k, c in state.conns)
			if (!c.authed) unauth++;
		if (unauth > MAX_UNAUTH_CONNS) {
			log("tcp: too many unauthenticated connections, rejecting");
			// 与 pair() 同理：刚建好的通道不在这里直接释放，延后到下一轮事件循环
			uloop.timer(0, function() { conn_close(conn); });
			continue;
		}
		let cid = conn.id;
		uloop.timer(AUTH_TIMEOUT_MS, function() {
			let c = state.conns[cid];
			if (c && !c.authed) {
				log("tcp: unauthenticated connection timed out");
				conn_close(c);
			}
		});
		conn.chan.request({
			method: "hello",
			data: { mac: state.self.mac, role: state.cfg.role,
			        nonce: conn.nonce },
			return: "ignore",
		});
	}
}

function setup_tcp() {
	tcp_srv = socket.create(socket.AF_INET,
		socket.SOCK_STREAM | socket.SOCK_NONBLOCK, 0);
	if (!tcp_srv) { log("tcp create failed"); return; }
	tcp_srv.setopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, true);
	if (!tcp_srv.bind("0.0.0.0:" + TCP_PORT) || !tcp_srv.listen(8)) {
		log("tcp bind/listen failed: " + socket.error());
		tcp_srv.close(); tcp_srv = null;
		exit(1);   // fail-fast：避免僵尸实例与正常实例竞争
	}
	uloop.handle(tcp_srv.fileno(), srv_accept, uloop.ULOOP_READ);
}

// ------------------------------------------------------- push helpers (CAP)
// 通道写失败时清理对端状态，避免僵尸连接导致守护进程崩溃
function peer_link_dead(mn, what) {
	let p = state.peers[mn];
	log(sprintf("%s to %s failed, marking peer offline", what, mn));
	if (!p) return;
	p.authed = false;
	p.chan = null;
	// p.conn 先置空再关闭，conn_close 不会再匹配到这个成员，这里补上复位
	peer_push_reset(p);
	for (let l in [ state.last_apply, state.last_backhaul,
	                state.last_wifi, state.last_guest, state.last_offload ])
		pending_result_fail(mn, l);
	if (p.conn) { let c = p.conn; p.conn = null; conn_close(c); }
}

// UDP 定向 leave：TCP 控制通道断开/半开时作为兜底，
// 只有主路由重置角色或删除该子路由才会发送，普通断链不发。
function send_leave_frame(mn) {
	udp_send({
		magic: MAGIC, ver: 1, type: "leave", role: state.cfg.role,
		mac: state.self.mac, ip: state.self.ip, name: state.self.name,
		target: maccolon(mn), nonce: state.self.nonce, ts: time(),
	});
}

// CAP 重置角色前通知所有已认证子AP退出组网，避免它们继续守着
// 已经不存在的 token/CAP
leave_all_peers = function() {
	let sent = 0;
	for (let mn, p in state.peers) {
		revoked_add(mn);
		send_leave_frame(mn);
		if (!p.authed || !p.chan) continue;
		try {
			p.chan.defer({
				method: "leave", data: {},
				data_cb: function() {}, cb: function() {},
			});
			sent++;
		} catch (e) {}
	}
	return sent;
};

push_aliases_to = function(mn) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return;
	try {
		p.chan.defer({
			method: "push_aliases",
			data: { aliases: state.aliases },
			data_cb: function() {}, cb: function() {},
		});
	} catch (e) {
		peer_link_dead(mn, "push_aliases");
	}
};

push_roam_to = function(mn) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return false;
	if (p.roam_pushing) return true; // 推送在途，避免 auth+report 竞争重复下发
	let roam = current_roam_cfg();
	let name = p.info?.name ?? p.name ?? mn;
	p.roam_pushing = true;
	try {
		p.chan.defer({
			method: "push_roam_config",
			data: { roam, members: member_list(), neighbors: member_nr() },
			data_cb: function(m) {
				p.roam_pushing = false;
				apply_result_update(mn, name, m?.ok ?? false, m?.ver ?? null, null, m?.kvr ?? null);
			},
			cb: function(rc) {
				// 成功时 data_cb 已写入结果；仅失败/超时标记 timeout
				if (rc != 0) {
					p.roam_pushing = false;
					apply_result_update(mn, name, false, null, "timeout");
				}
			},
		});
	} catch (e) {
		p.roam_pushing = false;
		peer_link_dead(mn, "push_roam_config");
		return false;
	}
	return true;
};

apply_result_update = function(mn, name, ok, ver, err, kvr) {
	if (!state.last_apply) return;
	for (let r in state.last_apply.results) {
		if (r.ap == maccolon(mn) || r.ap == mn) {
			r.ok = ok; r.ver = ver; r.error = err;
			if (kvr) r.kvr = kvr;
		}
	}
};

push_backhaul_to = function(mn) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return false;
	if (p.bh_pushing) return true;
	let bh = current_backhaul_cfg();
	let name = p.info?.name ?? p.name ?? mn;
	p.bh_pushing = true;
	try {
		p.chan.defer({
			method: "push_backhaul_config",
			data: { backhaul: bh },
			data_cb: function(m) {
				p.bh_pushing = false;
				apply_backhaul_result_update(mn, name, m?.ok ?? false, m?.ver ?? null, m?.error ?? null);
			},
			cb: function(rc) {
				if (rc != 0) {
					p.bh_pushing = false;
					apply_backhaul_result_update(mn, name, false, null, "timeout");
				}
			},
		});
	} catch (e) {
		p.bh_pushing = false;
		peer_link_dead(mn, "push_backhaul_config");
		return false;
	}
	return true;
};

// 把新的 SSID / 密码（按频段）推给成员 AP（SAP 收到后改写本地 wireless 并重启无线）
push_wifi_to = function(mn, ssids) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return false;
	if (p.wifi_pushing) return true;
	p.wifi_pushing = true;
	try {
		p.chan.defer({
			method: "push_wifi_config",
			data: { ssids: ssids },
			data_cb: function(m) {
				p.wifi_pushing = false;
				apply_wifi_result_update(mn, m?.ok ?? false, m?.error ?? null);
			},
			cb: function(rc) {
				if (rc != 0) {
					p.wifi_pushing = false;
					apply_wifi_result_update(mn, false, "timeout");
				}
			},
		});
	} catch (e) {
		p.wifi_pushing = false;
		peer_link_dead(mn, "push_wifi_config");
		return false;
	}
	return true;
};

apply_wifi_result_update = function(mn, ok, err) {
	if (!state.last_wifi) return;
	for (let r in state.last_wifi.results) {
		if (r.ap == maccolon(mn) || r.ap == mn) {
			r.ok = ok; r.error = err;
		}
	}
};

// 把访客网络配置推给成员 AP（SAP 收到后重建本机访客子网）
push_guest_to = function(mn, cfg) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) return false;
	if (p.guest_pushing) return true;
	p.guest_pushing = true;
	try {
		p.chan.defer({
			method: "push_guest_config",
			data: { guest: cfg },
			data_cb: function(m) {
				p.guest_pushing = false;
				apply_guest_result_update(mn, m?.ok ?? false, m?.error ?? null);
			},
			cb: function(rc) {
				if (rc != 0) {
					p.guest_pushing = false;
					apply_guest_result_update(mn, false, "timeout");
				}
			},
		});
	} catch (e) {
		p.guest_pushing = false;
		peer_link_dead(mn, "push_guest_config");
		return false;
	}
	return true;
};

apply_guest_result_update = function(mn, ok, err) {
	if (!state.last_guest) return;
	for (let r in state.last_guest.results) {
		if (r.ap == maccolon(mn) || r.ap == mn) {
			r.ok = ok; r.error = err;
		}
	}
};

apply_backhaul_result_update = function(mn, name, ok, ver, err) {
	if (!state.last_backhaul) return;
	for (let r in state.last_backhaul.results) {
		if (r.ap == maccolon(mn) || r.ap == mn) {
			r.ok = ok; r.ver = ver; r.error = err;
		}
	}
};

// CAP：把 flow offload 开关广播给所有已认证的子 AP，保证各页面看到同一状态
apply_offload_result_update = function(mn, ok, err) {
	if (!state.last_offload) return;
	for (let r in state.last_offload.results) {
		if (r.ap == maccolon(mn) || r.ap == mn) {
			r.ok = ok; r.error = err;
		}
	}
};

push_offload_to = function(mn, on) {
	let p = state.peers[mn];
	if (!p?.authed || !p.chan) {
		apply_offload_result_update(mn, false, "offline");
		return false;
	}
	if (p.offload_pushing) return true;
	if (on == null) {
		let cur = uci.cursor();
		cur.load("firewall");
		on = cur.get("firewall", "@defaults[0]", "flow_offloading") == "1";
	}
	p.offload_pushing = true;
	try {
		p.chan.defer({
			method: "push_offload",
			data: { enabled: on ? true : false },
			data_cb: function(m) {
				p.offload_pushing = false;
				apply_offload_result_update(mn, m?.ok ?? false, m?.error ?? null);
			},
			cb: function(rc) {
				if (rc != 0) {
					p.offload_pushing = false;
					apply_offload_result_update(mn, false, "timeout");
				}
			},
		});
	} catch (e) {
		p.offload_pushing = false;
		peer_link_dead(mn, "push_offload");
		return false;
	}
	return true;
};

// ------------------------------------------------------------------ ubus API
function find_client(key) {
	let local = local_clients();
	let leases = parse_leases();
	let neigh = parse_neigh();
	let best = null;
	for (let mn in device_members_of(key)) {
		let c = local[mn], pmn = macnorm(state.self.mac), ap = state.self.name;
		if (!c) {
			for (let pk, p in state.peers) {
				if (!p.clients?.[mn]) continue;
				c = p.clients[mn]; pmn = pk;
				ap = p.info?.name ?? p.name ?? pk;
				break;
			}
		}
		if (!c) continue;
		if (c.ip == null) c.ip = leases[mn]?.ip ?? neigh[mn]?.ip ?? null;
		if (c.hostname == null) c.hostname = leases[mn]?.hostname ?? null;
		if (!best || (c.type == "wifi" && best.c.type != "wifi") ||
		    (c.rssi != null && (best.c.rssi == null || int(c.rssi) > int(best.c.rssi))))
			best = { mn, c, pmn, ap };
	}
	if (!best) return null;
	return { node: client_node(best.mn, best.c, best.pmn), ap: best.ap };
}

let api_obj = {
	status: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			let online = 0, nclients = 0;
			for (let mn, p in state.peers) {
				if (p.authed) online++;
				nclients += length(keys(p.clients ?? {}));
			}
			nclients += length(keys(local_clients()));
			// SAP 以 CAP 下发的概览为准，成员 AP 计数与主AP保持一致
			let peers_total = length(keys(state.peers));
			if (state.cfg.role == "sap" && type(state.roster?.aps) == "array") {
				let o = 0, t = 0;
				let self_mn = macnorm(state.self.mac);
				for (let a in state.roster.aps) {
					if (a.id == self_mn) continue;
					t++;
					if (a.online) o++;
				}
				online = o; peers_total = t;
			}
			return {
				version: DAEMON_VERSION,
				daemon_started: daemon_started,
				kvr: applied_kvr(current_roam_cfg().ssids),
				role: state.cfg.role,
				role_ready: state.role_ready != false,
				name: state.self.name,
				mac: state.self.mac, ip: state.self.ip,
				cap_ip: state.cfg.cap_ip != "" ? state.cfg.cap_ip : state.cap_learned,
				model: state.self.model, firmware: state.self.firmware,
				uptime: self_uptime(),
				peers_online: online, peers_total,
				clients_total: nclients,
				roam: current_roam_cfg(),
				backhaul: current_backhaul_cfg(),
				alias_ver: state.aliases.ver,
				// SAP 自身不产生这些结果，用 CAP 下发的同一份数据展示
				last_apply: state.cfg.role == "sap"
					? (state.cap_last_apply ?? state.last_apply) : state.last_apply,
				last_backhaul: state.cfg.role == "sap"
					? (state.cap_last_backhaul ?? state.last_backhaul) : state.last_backhaul,
				results_from_cap: state.cfg.role == "sap" &&
					(state.cap_last_apply != null || state.cap_last_backhaul != null),
			};
		},
	},
	topology: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			device_group_refresh();
			return build_topology();
		},
	},
	device_history: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			device_group_refresh();
			return devlist_view();
		},
	},
	wake: {
		args: { ubus_rpc_session: "", mac: "" },
		call: function(req) {
			let key = device_key(req.args.mac ?? "");
			if (!state.devices[key]) {
				key = macnorm(req.args.mac ?? "");
				if (!state.devices[key])
					return { ok: false, error: "unknown_device" };
			}
			if (state.devices[key].online)
				return { ok: false, error: "already_online" };
			let members = device_members_of(key);
			if (!length(members))
				return { ok: false, error: "invalid_mac" };
			let sent = 0;
			for (let mn in members)
				if (length(mn) == 12) sent += wol_send(mn);
			if (!sent) return { ok: false, error: "send_failed" };
			return { ok: true, sent, mac: maccolon(members[0]) };
		},
	},
	client_detail: {
		args: { ubus_rpc_session: "", mac: "" },
		call: function(req) {
			let mac = req.args.mac;
			if (!mac) return libubus.STATUS_INVALID_ARGUMENT;
			let r = find_client(devnorm(mac));
			if (!r) return libubus.STATUS_NOT_FOUND;
			return { ok: true, client: r.node, ap: r.ap };
		},
	},
	set_alias: {
		args: { ubus_rpc_session: "", mac: "", name: "", icon: "", note: "" },
		call: function(req) {
			let a = req.args;
			if (!a.mac) return libubus.STATUS_INVALID_ARGUMENT;
			if (state.cfg.role == "sap" && state.link?.authed) {
				// forward to CAP; CAP broadcasts the new alias table
				try {
					state.link.chan.defer({
						method: "alias_update",
						data: { mac: a.mac, name: a.name, icon: a.icon, note: a.note },
						data_cb: function() {}, cb: function() {},
					});
				} catch (e) {
					sap_disconnect();
					return { ok: false, error: "link_down" };
				}
				return { ok: true, forwarded: true };
			}
			if (!alias_apply(a.mac, a.name, a.icon, a.note))
				return { ok: false, error: "invalid_mac" };
			alias_broadcast();
			return { ok: true, ver: state.aliases.ver };
		},
	},
	set_pin: {
		args: { ubus_rpc_session: "", mac: "", ap: "" },
		call: function(req) {
			let a = req.args;
			if (!a.mac) return libubus.STATUS_INVALID_ARGUMENT;
			// SAP 侧改动交给 CAP 统一保存并广播，避免各 AP 记录不一致
			if (state.cfg.role == "sap" && state.link?.authed) {
				try {
					state.link.chan.defer({
						method: "pin_update",
						data: { mac: a.mac, ap: a.ap ?? "" },
						data_cb: function() {}, cb: function() {},
					});
				} catch (e) {
					sap_disconnect();
					return { ok: false, error: "link_down" };
				}
				return { ok: true, forwarded: true };
			}
			let r = pin_apply(a.mac, a.ap ?? "");
			if (r.ok) alias_broadcast();
			return r;
		},
	},
	ungroup_device: {
		args: { ubus_rpc_session: "", mac: "" },
		call: function(req) {
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let mn = macnorm(req.args.mac ?? "");
			if (length(mn) != 12)
				return { ok: false, error: "invalid_mac" };
			let r = device_ungroup(mn);
			if (r.ok) {
				ban_apply(true);
			}
			return r;
		},
	},
	set_role: {
		args: { ubus_rpc_session: "", role: "" },
		call: function(req) {
			let r = req.args.role;
			if (index([ "cap", "sap", "unconfigured" ], r) < 0)
				return libubus.STATUS_INVALID_ARGUMENT;
			if (r == "sap")
				return { ok: false, error: "sap_via_pairing" };
			state.role_ready = false;
			let was_cap = state.cfg.role == "cap";
			state.cfg.role = r;
			if (r == "cap") ensure_token();
			if (r == "unconfigured") {
				state.cfg.token = "";
				state.cfg.cap_ip = "";
			}
			save_config();
			if (r == "unconfigured") {
				// 先让所有在线子AP退出组网，再清理本机；稍等片刻
				// 让 leave 帧写出去，避免连接被立即断开
				if (was_cap) leave_all_peers();
				uloop.timer(400, apply_role_change);
			} else {
				apply_role_change();
			}
			return { ok: true, role: r };
		},
	},
	get_roam: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			// SAP 侧用 CAP 下发的全网络概览，避免 SSID 组 AP 数量与成员列表
			// 只看到本机（显示 1 台）而与主AP不一致
			let use_roster = (state.cfg.role == "sap" && state.roster?.groups);
			let members = member_list();
			if (use_roster && type(state.roster.aps) == "array") {
				members = [];
				for (let a in state.roster.aps)
					push(members, { mac: maccolon(a.id), name: a.name ?? a.id });
			}
			return {
				roam: current_roam_cfg(),
				groups: use_roster ? state.roster.groups : ssid_groups(),
				members,
				kvr: applied_kvr(current_roam_cfg().ssids),
			};
		},
	},
	set_roam: {
		args: {
			ubus_rpc_session: "",
			enabled: false, ssids: [], r_fast: true, ft_mode: "",
			ft_over_ds: false, k_neighbor: false,
			k_beacon: false, v_bss_transition: false,
			rssi_profile: "", rssi_threshold: 0,
		},
		call: function(req) {
			let a = req.args;
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let profile = a.rssi_profile ?? "balanced";
			if (index([ "aggressive", "balanced", "conservative", "custom" ], profile) < 0)
				profile = "balanced";
			let threshold = int(a.rssi_threshold ?? 0);
			if (profile != "custom" || threshold == 0)
				threshold = rssi_preset(profile);
			if (threshold > -30) threshold = -30;
			if (threshold < -95) threshold = -95;
			let cur = uci.cursor();
			cur.load("wifiroam");
			let ver = int(cur.get("wifiroam", "roam", "config_ver") ?? "0") + 1;
			cur.set("wifiroam", "roam", "enabled", a.enabled ? "1" : "0");
			cur.set("wifiroam", "roam", "ssids", a.ssids ?? []);
			cur.set("wifiroam", "roam", "r_fast", a.r_fast ? "1" : "0");
			cur.set("wifiroam", "roam", "ft_mode",
				a.ft_mode == "explicit" ? "explicit" : "simple");
			cur.set("wifiroam", "roam", "ft_over_ds", a.ft_over_ds ? "1" : "0");
			cur.set("wifiroam", "roam", "k_neighbor", a.k_neighbor ? "1" : "0");
			cur.set("wifiroam", "roam", "k_beacon", a.k_beacon ? "1" : "0");
			cur.set("wifiroam", "roam", "v_bss_transition",
				a.v_bss_transition ? "1" : "0");
			cur.set("wifiroam", "roam", "rssi_profile", profile);
			cur.set("wifiroam", "roam", "rssi_threshold", "" + threshold);
			cur.set("wifiroam", "roam", "config_ver", "" + ver);
			cur.commit("wifiroam");

			let roam = current_roam_cfg();
			let members = member_list();
			let results = [];
			let lr = apply_roam_local(roam, members);
			// 主AP 自己也写一份邻居报告，客户端在 CAP 上同样能收到候选列表
			if (roam.enabled) {
				apply_neighbors(member_nr());
				state._nr_sig = neighbor_sig();
			}
			push(results, { ap: state.self.mac, name: state.self.name,
			                ok: lr.ok, ver: lr.ver, kvr: applied_kvr(roam.ssids) });
			// 先落 last_apply，再推送，才能收集到各 SAP 的异步回执
			state.last_apply = { ts: time(), ver, results };
			for (let mn, p in state.peers) {
				if (!p.authed) continue;
				push(results, { ap: p.mac ?? maccolon(mn),
				                name: p.info?.name ?? p.name ?? mn,
				                ok: null, error: "pending" });
				push_roam_to(mn);
			}
			return { ok: true, ver, results };
		},
	},
	precheck: {
		args: { ubus_rpc_session: "" },
		call: function(req) { return precheck(); },
	},
	get_backhaul: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			return {
				backhaul: current_backhaul_cfg(),
				radios: wifi_radios(),
				caps: backhaul_caps(false),
				self: { mac: state.self.mac, name: state.self.name },
			};
		},
	},
	// 「无线设置」：读取本机 SSID / 密码状态（SAP 上也返回本机值，仅展示）
	get_wifi: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			let s = wifi_summary();
			s.role = state.cfg.role;
			s.last = state.last_wifi ?? null;
			return s;
		},
	},
	// 改名 / 改密码：主AP 生效后同步到所有已配对 AP。
	// ifaces = [{ band, ssid, key }]：每个频段一个名称/密码（多频合一时各项相同）
	set_wifi: {
		args: { ubus_rpc_session: "", unified: false, ifaces: [] },
		call: function(req) {
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let list = req.args.ifaces;
			if (type(list) != "array" || length(list) < 1)
				return { ok: false, error: "ssid_invalid" };

			let ssids = [];
			for (let it in list) {
				let ssid = trim(it.ssid ?? "");
				let key = it.key ?? "";
				if (length(ssid) < 1 || length(ssid) > 32)
					return { ok: false, error: "ssid_invalid" };
				// WPA2/WPA3 的口令为 8-63 字符；64 位十六进制也接受（原始 PSK）
				if (key != "" && (length(key) < 8 || length(key) > 64))
					return { ok: false, error: "key_invalid" };
				push(ssids, { band: it.band ?? "?", ssid: ssid, key: key });
			}

			// 密码留空 = 使用主路由当前密码：按频段读取本机现有口令补全，
			// 统一无线后子 AP 会改成与主路由相同的密码，而不是保留各自旧密码
			let cur0 = uci.cursor();
			cur0.load("wireless");
			let cur_key = {};
			cur0.foreach("wireless", "wifi-iface", function(s) {
				if (s.mode && s.mode != "ap") return;
				if (s.wifiroam_guest == "1") return;
				// 回程隐藏 AP 的口令与前台无关，不能拿来补全前台密码
				if (s[".name"] == BACKHAUL_SECTION) return;
				let band = cur0.get("wireless", s.device, "band") ?? "?";
				if (cur_key[band] == null) cur_key[band] = s.key ?? "";
			});
			for (let it in ssids)
				if (it.key == "" && (cur_key[it.band] ?? "") != "")
					it.key = cur_key[it.band];
			// 多频合一：各频段强制使用同一个口令（取第一个非空值），
			// 避免 2.4G/5G 原本密码不同导致合一后终端连不上
			if (req.args.unified) {
				let common = "";
				for (let it in ssids)
					if (it.key != "") { common = it.key; break; }
				if (common != "")
					for (let it in ssids)
						it.key = common;
			}

			// 漫游组记录里的 SSID 跟随改名（两频段同名时按频段逐条映射）
			let pairs = [];
			for (let it in wifi_summary().ifaces) {
				for (let s in ssids)
					if (s.band == it.band) push(pairs, { old: it.ssid, new: s.ssid });
			}
			roam_rename_ssids(pairs);

			// 先把响应发回去，再在定时器里干重活（改 UCI、后台重启无线、
			// 逐个通道下发给成员 AP）。守护进程是单线程的，干活期间无法回
			// ubus，先回包页面才不会一直「加载中」；前端本来就会轮询 get_wifi。
			let results = [ { ap: state.self.mac, name: state.self.name,
			                 ok: null, error: null } ];
			let targets = [];
			for (let mn, p in state.peers) {
				if (!p.authed) continue;
				push(targets, mn);
				push(results, { ap: p.mac ?? maccolon(mn),
				                name: p.info?.name ?? p.name ?? mn,
				                ok: null, error: "pending" });
			}
			state.last_wifi = { ts: time(), ssids: ssids, results: results };
			uloop.timer(50, function() {
				let lr = apply_wifi_local(ssids);
				results[0].ok = lr.ok;
				results[0].error = lr.ok ? null : "no_ap_iface";
				for (let mn in targets)
					push_wifi_to(mn, ssids);
			});
			return { ok: true, results: results };
		},
	},
	// 访客网络：读取本机配置（SAP 上也返回本机值）
	get_guest: {
		args: { ubus_rpc_session: "" },
		call: function(req) { return guest_summary(); },
	},
	// 保存访客网络：主AP 生效后同步到所有已配对 AP
	set_guest: {
		args: {
			ubus_rpc_session: "", enabled: false, ssid: "", key: "",
			bandwidth: 0, schedule: false, start: "", end: "",
			allow_lan: false, open: false,
		},
		call: function(req) {
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let a = req.args;
			let prev = guest_cfg();
			let enabled = a.enabled ? true : false;
			let ssid = trim(a.ssid ?? "");
			let key = a.key ?? "";
			// 开放网络（无密码）：显式标记，避免和「留空沿用旧密码」混淆
			let open_net = a.open ? true : false;

			if (open_net)
				key = "";
			else if (key == "")
				key = prev.key;

			if (enabled) {
				if (length(ssid) < 1 || length(ssid) > 32)
					return { ok: false, error: "ssid_invalid" };
				if (!open_net) {
					// 密码留空沿用旧密码，密码框只改名称时不必重输
					if (key == "") return { ok: false, error: "key_invalid" };
					if (length(key) < 8 || length(key) > 64)
						return { ok: false, error: "key_invalid" };
				}
			}
			if (key != "" && (length(key) < 8 || length(key) > 64))
				return { ok: false, error: "key_invalid" };

			let start = trim(a.start ?? prev.start);
			let end = trim(a.end ?? prev.end);
			if (hhmm_minutes(start) == null || hhmm_minutes(end) == null)
				return { ok: false, error: "time_invalid" };

			let bandwidth = int(a.bandwidth ?? 0);
			if (bandwidth < 0) bandwidth = 0;
			if (bandwidth > 1000) bandwidth = 1000;

			let cfg = {
				enabled: enabled,
				ssid: ssid != "" ? ssid : prev.ssid,
				key: key,
				bandwidth: bandwidth,
				schedule: a.schedule ? true : false,
				start: start, end: end,
				allow_lan: a.allow_lan ? true : false,
				ver: prev.ver + 1,
			};

			if (!guest_save_local(cfg))
				return { ok: false, error: "invalid" };
			let lr = apply_guest_local(guest_cfg());

			let results = [ { ap: state.self.mac, name: state.self.name,
			                 ok: lr.ok, error: lr.ok ? null : "invalid" } ];
			for (let mn, p in state.peers) {
				if (!p.authed) continue;
				push(results, { ap: p.mac ?? maccolon(mn),
				                name: p.info?.name ?? p.name ?? mn,
				                ok: null, error: "pending" });
				push_guest_to(mn, cfg);
			}
			state.last_guest = { ts: time(), config: cfg, results: results };
			return { ok: lr.ok, results: results };
		},
	},
	set_backhaul: {
		args: {
			ubus_rpc_session: "", enabled: false,
			ssid: "", key: "", device: "", mode: "",
		},
		call: function(req) {
			let a = req.args;
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let mode = a.mode ?? "auto";
			if (index(BACKHAUL_MODES, mode) < 0) mode = "auto";
			// 手动选择的方式不做能力否决：允许用户在探测不准时强制尝试，
			// 由 apply_backhaul_local 下发后由运行时自检判定成败。
			let prev = current_backhaul_cfg();
			let ssid = (a.ssid ?? "") != "" ? a.ssid : BACKHAUL_DEFAULT_SSID;
			let key = a.key ?? "";
			if (key == "" && a.enabled)
				key = prev.key != "" ? prev.key : randhex(16);
			let ver = (prev.config_ver ?? 0) + 1;

			let cur = uci.cursor();
			cur.load("wifiroam");
			cur.set("wifiroam", "backhaul", "enabled", a.enabled ? "1" : "0");
			cur.set("wifiroam", "backhaul", "mode", mode);
			cur.set("wifiroam", "backhaul", "ssid", ssid);
			cur.set("wifiroam", "backhaul", "key", key);
			cur.set("wifiroam", "backhaul", "device", a.device ?? "");
			cur.set("wifiroam", "backhaul", "config_ver", "" + ver);
			cur.commit("wifiroam");

			let bh = current_backhaul_cfg();
			let results = [];
			let lr = apply_backhaul_local(bh, "cap");
			push(results, { ap: state.self.mac, name: state.self.name,
			                ok: lr.ok, ver: lr.ver, error: lr.error ?? null,
			                mode: lr.mode ?? "", channel: lr.channel ?? "" });
			state.last_backhaul = { ts: time(), ver, results };
			for (let mn, p in state.peers) {
				if (!p.authed) continue;
				push(results, { ap: p.mac ?? maccolon(mn),
				                name: p.info?.name ?? p.name ?? mn,
				                ok: null, error: "pending" });
				push_backhaul_to(mn);
			}
			return { ok: true, ver, results, backhaul: bh };
		},
	},
	discover: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			let out = [];
			let known = member_mac_set();
			for (let mn, d in state.discovered) {
				if (known[mn]) continue;   // 已配对成员，含其全部接口 MAC
				push(out, {
					mac: d.mac, ip: d.ip, lan_ip: d.lan_ip ?? null,
					name: d.name, model: d.model, last_seen: d.last_seen,
				});          // 不下发 nonce，配对所需凭据仅留在守护进程内
			}
			return { devices: out };
		},
	},
	pair: {
		args: { ubus_rpc_session: "", mac: "" },
		call: function(req) {
			let mac = req.args.mac;
			if (!mac) return libubus.STATUS_INVALID_ARGUMENT;
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let mn = macnorm(mac);
			let d = state.discovered[mn];
			if (!d) return { ok: false, error: "not_found" };
			if (!d.ip) return { ok: false, error: "no_ip" };
			// 重新配对时解除之前的删除标记
			revoked_del(mn);

			let addr = socket.sockaddr({ address: d.ip, port: TCP_PORT });
			let sock = socket.create(socket.AF_INET,
				socket.SOCK_STREAM | socket.SOCK_NONBLOCK, 0);
			if (!addr || !sock) return { ok: false, error: "socket" };
			sock.connect(addr);
			let done = false, closed = false;
			let chan = null;
			// 不能在 channel 回调里直接 disconnect：ubus 通道还在处理
			// 当前响应，立即释放会踩到已释放的对象，导致守护进程崩溃、
			// procd 5 秒后重新拉起（页面一直转圈）。
			function close_chan() {
				if (closed) return;
				closed = true;
				let c = chan;
				chan = null;
				if (c) { try { c.disconnect(); } catch (e) {} }
			}
			chan = libubus.open_channel(sock,
				function(req2) {
					if (req2.type == "hello" && chan) {
						try {
							chan.defer({
								method: "join",
								data: {
									token: state.cfg.token,
									cap_ip: state.self.ip,
									nonce_echo: d.nonce,
									// 配对成功后把新节点切到中继 AP 模式
									relay_ap: true,
								},
								data_cb: function(m) {
									done = true;
									if (m?.ok) {
										push_event("paired", d.mac, d.ip);
										// 同一 daemon 实例在切换角色前可能已用另一个接口
										// MAC 发过发现广播，按 nonce 一并清除，避免刚添加
										// 的设备又出现在「发现新设备」列表里
										let drop = [];
										for (let key, item in state.discovered)
											if (key == mn ||
											    (d.nonce != null && item.nonce == d.nonce))
												push(drop, key);
										for (let key in drop)
											delete state.discovered[key];
									}
									uloop.timer(0, close_chan);
								},
								cb: function(rc) {
									// 成功时 data_cb 已处理；仅失败时兜底关闭
									if (rc != 0)
										uloop.timer(0, close_chan);
								},
							});
						} catch (e) {
							uloop.timer(0, close_chan);
						}
					}
					return 0;
				},
				function() { done = true; closed = true; chan = null; });
			uloop.timer(8000, function() {
				if (!done) {
					done = true;
					close_chan();
				}
			});
			return { ok: true, ip: d.ip };
		},
	},
	unpair: {
		args: { ubus_rpc_session: "", mac: "" },
		call: function(req) {
			let mac = req.args.mac;
			if (!mac) return libubus.STATUS_INVALID_ARGUMENT;
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let mn = macnorm(mac);
			let p = state.peers[mn];
			if (!p) return { ok: false, error: "not_found" };
			// TCP 与 UDP 双通道通知：子路由据此关闭中继 AP 模式并恢复接口。
			// 同时记入删除列表，子路由当时离线、错过通知时重连也会被拒绝。
			revoked_add(mn);
			send_leave_frame(mn);
			if (p.chan)
				try {
					p.chan.defer({
						method: "leave", data: {},
						data_cb: function() {}, cb: function() {},
					});
				} catch (e) {}
			delete state.peers[mn];
			// 被移除的成员不会再回执，结果表里它的「推送中」直接结束
			for (let l in [ state.last_apply, state.last_backhaul,
			                state.last_wifi, state.last_guest, state.last_offload ])
				pending_result_fail(mn, l);
			push_event("unpaired", maccolon(mn), p.name ?? "");
			return { ok: true };
		},
	},
	roam_log: {
		args: { ubus_rpc_session: "", limit: 0 },
		call: function(req) {
			let limit = int(req.args.limit ?? 50);
			if (limit <= 0) limit = 50;
			if (limit > MAX_EVENTS) limit = MAX_EVENTS;
			let ev = state.events;
			if (length(ev) > limit)
				ev = slice(ev, length(ev) - limit);
			return { events: ev };
		},
	},
	ban_list: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			let lt = localtime(time());
			let nowmin = int(lt.hour) * 60 + int(lt.min);
			let items = [];
			for (let b in ban_read()) {
				push(items, {
					mac: b.mac, name: b.name, global: b.global == true,
					timeon: b.timeon, timeoff: b.timeoff,
					weekdays: b.weekdays,
					active: state.ban.enabled && ban_in_window(b, lt, nowmin),
				});
			}
			return {
				ok: state.cfg.role == "cap",
				error: state.cfg.role == "cap" ? "" : "not_cap",
				enabled: state.ban.enabled,
				items,
				blocked: sort(keys(state.ban.active)),
			};
		},
	},
	set_ban: {
		args: { ubus_rpc_session: "", enabled: false },
		call: function(req) {
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let on = req.args.enabled ? true : false;
			let cur = uci.cursor();
			cur.load("wifiroam");
			if (cur.get("wifiroam", "schedule") == null)
				cur.set("wifiroam", "schedule", "schedule");
			cur.set("wifiroam", "schedule", "enabled", on ? "1" : "0");
			cur.commit("wifiroam");
			state.ban.enabled = on;
			ban_apply(true);
			return { ok: true, enabled: on };
		},
	},
	ban_set: {
		args: { ubus_rpc_session: "", mac: "", name: "",
		        timeon: "", timeoff: "", weekdays: "" },
		call: function(req) {
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let a = req.args;
			let raw = sprintf("%s", a.mac ?? "");
			let global = raw == "*";
			let mn = global ? "*" : device_key(raw);
			if (!global && length(mn) != 12 && !match(mn, /^g[0-9a-f]{12}$/))
				return { ok: false, error: "invalid_mac" };
			let on = ban_hm(a.timeon), off = ban_hm(a.timeoff);
			if (on == null || off == null)
				return { ok: false, error: "invalid_time" };
			let days = ban_weekdays(a.weekdays);
			if (!length(days))
				return { ok: false, error: "invalid_weekdays" };
			let name = a.name ?? "";
			if (name == "" && !global)
				name = find_client(mn)?.node?.name ?? "";

			let cur = uci.cursor();
			cur.load("wifiroam");
			let sid = null, old = [];
			cur.foreach("wifiroam", "ban", function(s) {
				let smac = sprintf("%s", s.mac ?? "");
				let hit = global ? (smac == "*") : (device_key(smac) == mn);
				if (hit) {
					if (!sid) sid = s[".name"];
					push(old, s[".name"]);
				}
			});
			if (!sid) {
				sid = cur.add("wifiroam", "ban");
				cur.set("wifiroam", sid, "mac", mn);
			}
			cur.set("wifiroam", sid, "mac", mn);
			cur.set("wifiroam", sid, "name", name);
			cur.delete("wifiroam", sid, "enabled");
			cur.set("wifiroam", sid, "timeon", ban_hm_str(on));
			cur.set("wifiroam", sid, "timeoff", ban_hm_str(off));
			cur.set("wifiroam", sid, "weekdays", join(" ", days));
			for (let id in old)
				if (id != sid) cur.delete("wifiroam", id);
			cur.commit("wifiroam");
			// 首次保存时段时总开关默认开启（已显式关闭的保持关闭）
			ban_reload_enabled();
			ban_apply(true);
			let blocked = false;
			if (global) {
				blocked = length(keys(state.ban.active)) > 0;
			} else {
				for (let member in device_members_of(mn))
					if (state.ban.active[member]) blocked = true;
			}
			return { ok: true, mac: mn, blocked };
		},
	},
	ban_del: {
		args: { ubus_rpc_session: "", mac: "" },
		call: function(req) {
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let raw = sprintf("%s", req.args.mac ?? "");
			let global = raw == "*";
			let mn = global ? "*" : device_key(raw);
			let cur = uci.cursor();
			cur.load("wifiroam");
			let old = [];
			cur.foreach("wifiroam", "ban", function(s) {
				let smac = sprintf("%s", s.mac ?? "");
				let hit = global ? (smac == "*") : (device_key(smac) == mn);
				if (hit) push(old, s[".name"]);
			});
			if (!length(old)) return { ok: false, error: "not_found" };
			for (let sid in old) cur.delete("wifiroam", sid);
			cur.commit("wifiroam");
			ban_reload_enabled();
			ban_apply(true);
			return { ok: true };
		},
	},
	/* 硬件/软件 flow offload 状态：fw4 的 flowtable 一旦命中，后续数据包会绕过
	   netfilter 链。这里读 fw4 的实际 forward 链判断是否真的生效。 */
	offload_status: {
		args: { ubus_rpc_session: "" },
		call: function(req) {
			let cur = uci.cursor();
			cur.load("firewall");
			let sw = cur.get("firewall", "@defaults[0]", "flow_offloading") == "1";
			let hw = cur.get("firewall", "@defaults[0]", "flow_offloading_hw") == "1";
			let active = index(cmd_output("nft list chain inet fw4 forward 2>/dev/null"),
				"flow add") >= 0;
			return { enabled: sw, hw: hw, active: active,
			         role: state.cfg.role,
			         last: state.last_offload };
		},
	},
	set_offload: {
		args: { ubus_rpc_session: "", enabled: false },
		call: function(req) {
			// 硬件加速统一由主 AP 控制，子 AP 不接受本机开关操作
			if (state.cfg.role != "cap")
				return { ok: false, error: "not_cap" };
			let on = req.args.enabled ? true : false;
			let ok = offload_apply(on);
			if (!ok)
				return { ok: false, error: "no_firewall_defaults" };
			let results = [ { ap: state.self.mac, name: state.self.name, ok: true } ];
			for (let mn, p in state.peers) {
				if (!p.authed) continue;
				push(results, { ap: p.mac ?? maccolon(mn),
				                name: p.info?.name ?? p.name ?? mn,
				                ok: null, error: "pending" });
			}
			state.last_offload = { ts: time(), enabled: on, results: results };
			for (let mn, p in state.peers)
				if (p.authed) push_offload_to(mn, on);
			return { ok: true, enabled: on, results: results };
		},
	},
};

// ------------------------------------------------------- RSSI steering (11v)
// 信号低于阈值时，通过 hostapd 的 BSS Transition Management 主动引导终端
// 切换到更合适的 AP。CAP/SAP 各自对自己下挂的终端执行，避免跨节点转发。
// 只读 hostapd 客户端表（不跑 iw station dump / 不解析租约），可支撑 2s 级检测。
function wifi_stations(ifaces) {
	let out = [];
	ifaces ??= wifi_ifaces();
	// AP 自身接口（无线回程 STA 口等）不是终端，不参与引导
	let excl = {};
	for (let m in keys(state.self.ifaces ?? {})) excl[m] = true;
	for (let pmn, p in state.peers)
		for (let m in keys(p.info?.ifaces ?? {})) excl[m] = true;
	for (let w in ifaces) {
		if (!w.ifname) continue;
		let res = ubusc.call("hostapd." + w.ifname, "get_clients");
		if (!res?.clients) continue;
		for (let mac, ci in res.clients) {
			let mn = macnorm(mac);
			if (length(mn) != 12 || excl[mn]) continue;
			push(out, {
				mn, mac: uc(mac), ifname: w.ifname, ssid: w.ssid,
				rssi: ci.signal ?? null,
				connected_time: ci.connected_time ?? null,
			});
		}
	}
	return out;
}

function steer_tick() {
	if (state.cfg.role == "unconfigured") return;
	let roam = current_roam_cfg();
	if (!roam.enabled || !roam.v_bss_transition) return;
	let threshold = roam.rssi_threshold;
	if (threshold == null || threshold >= 0) return;
	if (!length(roam.ssids)) return;

	let has_peer = false;
	for (let mn, p in state.peers)
		if (p.authed) { has_peer = true; break; }
	if (!has_peer) return;   // 单 AP 无处分流，引导只会让终端掉线

	let now = time();
	// 本机各口的 BSSID 与全网候选邻居报告：BTM 带候选列表时终端才知道该迁到哪
	let ifaces = wifi_ifaces();
	let own = wifi_nr(ifaces);
	let bssid_of = {};
	for (let e in own) bssid_of[e.ifname] = e.bssid;
	let pool = state.roam_neighbors ?? [];
	if (!length(pool)) pool = own;

	let seen = {};
	let stations = wifi_stations(ifaces);
	let stmap = {};
	for (let s in stations) stmap[s.mn] = s;
	for (let s in stations) {
		let mn = s.mn;
		seen[mn] = true;
		// 固定 AP 的终端完全退出自动引导：钉在本 AP 时信号再差也不迁走
		if (pin_of(mn)) {
			delete state.steer_tries[mn];
			delete state.steer_low[mn];
			continue;
		}
		if (s.ssid == null || index(roam.ssids, s.ssid) < 0) {
			delete state.steer_low[mn];
			continue;
		}
		let rssi = s.rssi;
		if (rssi == null) continue;
		rssi = int(rssi);
		if (rssi >= threshold) {
			delete state.steer_tries[mn];
			delete state.steer_low[mn];
			continue;
		}
		// 连续多次采样都低于阈值才动作，避免瞬时抖动导致来回引导
		let low = int(state.steer_low[mn] ?? 0) + 1;
		state.steer_low[mn] = low;
		if (low < STEER_LOW_SAMPLES) continue;
		if (s.connected_time != null && int(s.connected_time) < MIN_STEER_ASSOC) {
			delete state.steer_tries[mn];
			continue;
		}
		if (now - (state.steer_last[mn] ?? 0) < STEER_COOLDOWN) continue;
		let tries = int(state.steer_tries[mn] ?? 0);
		if (tries >= STEER_KICK_AFTER) {
			// 刚被踢过又回到原 AP，说明附近没有更强的 AP，别再反复踢
			if (int(state.steer_mute[mn] ?? 0) > now) continue;
			try {
				ubusc.call("hostapd." + s.ifname, "del_client", {
					addr: maccolon(mn), deauth: true, reason: 1, ban_time: 0,
				});
				state.kick_last[mn] = now;
				state.steer_mute[mn] = now + STEER_KICK_COOLDOWN;
				state.steer_tries[mn] = 0;
				state.steer_last[mn] = now;
				push_event("roam_kick", maccolon(mn),
					sprintf("rssi=%d < %d", rssi, threshold),
					client_name_of(mn, stmap));
			} catch (e) {
				log("kick " + mn + " failed");
			}
			continue;
		}
		// 同 SSID、非当前 BSS 的候选列表（含其他频段与其他 AP）
		let cand = [];
		let cur_bssid = bssid_of[s.ifname] ?? "";
		for (let e in pool) {
			if ((e.ssid ?? "") != (s.ssid ?? "")) continue;
			if (e.bssid == cur_bssid || !e.nr) continue;
			push(cand, e.nr);
		}
		try {
			let req = {
				addr: maccolon(mn),
				disassociation_imminent: true,
				disassociation_timer: 3,
				validity_period: 5,
			};
			if (length(cand)) {
				req.abridged = true;
				req.neighbors = cand;
			}
			ubusc.call("hostapd." + s.ifname, "bss_transition_request", req);
			state.steer_last[mn] = now;
			state.steer_tries[mn] = tries + 1;
			push_event("roam_steer", maccolon(mn),
				sprintf("rssi=%d < %d cand=%d", rssi, threshold, length(cand)),
				client_name_of(mn, stmap));
		} catch (e) {
			log("steer " + mn + " failed");
		}
	}
	// 终端已离开本机（漫游成功/离线）：清空引导计数，避免下次关联时继承
	for (let mn in keys(state.steer_tries))
		if (!seen[mn]) {
			delete state.steer_tries[mn];
			delete state.steer_low[mn];
			delete state.steer_last[mn];
		}
	for (let mn in keys(state.steer_low))
		if (!seen[mn]) delete state.steer_low[mn];
}

// 固定 AP：把终端钉在某台 AP 上；连到别的 AP 时主动断开并短时禁入，
// 迫使它回到目标 AP（信号差也不放开）。
function pin_tick() {
	if (state.cfg.role == "unconfigured") return;
	let pin = state.aliases.pin;
	if (!pin || !length(keys(pin))) return;
	let self_mn = macnorm(state.self.mac);
	let now = time();
	let clients = local_clients();
	for (let mn, c in clients) {
		if (c.type != "wifi" || !c.ifname) continue;
		let ap = pin_of(mn);
		if (!ap || ap == self_mn) continue;
		if (now - int(state.pin_last[mn] ?? 0) < PIN_KICK_COOLDOWN) continue;
		try {
			ubusc.call("hostapd." + c.ifname, "del_client", {
				addr: maccolon(mn), deauth: true, reason: 1,
				ban_time: PIN_BAN_MS,
			});
			state.pin_last[mn] = now;
			push_event("pin_kick", maccolon(mn),
				sprintf("%s → %s", ap_display(self_mn), ap_display(ap)),
				client_name_of(mn, clients));
		} catch (e) {
			log("pin kick " + mn + " failed");
		}
	}
}

// ---------------------------------------------------------------- lifecycle
ensure_token = function() {
	if (state.cfg.role == "cap" && state.cfg.token == "") {
		state.cfg.token = sha256(sprintf("wifiroam-%d-%d-%s",
			time(), rand(), state.self.mac));
		save_config();
		log("generated new network token");
	}
};

reconfigure = function() {
	load_config();
	state.self.name = state.cfg.name != "" ? state.cfg.name : state.self.hostname;
	sap_disconnect();
	// 角色切换后所有成员都会清掉，它们不会再来回执：结果表里挂着的
	// 「推送中」先收尾，否则页面会一直显示等待
	for (let mn in keys(state.peers))
		for (let l in [ state.last_apply, state.last_backhaul,
		                state.last_wifi, state.last_guest, state.last_offload ])
			pending_result_fail(mn, l);
	state.peers = {};
	state.cap_learned = null;
	state.prev_clients = null;
	state.wired_seen = {};
	state.prev_owner = null;
	state.steer_last = {};
	state.steer_tries = {};
	state.steer_mute = {};
	state.kick_last = {};
	state.pin_last = {};
	send_hello();
	ban_apply(true);
};

// 运行中切换角色（手动设为主AP / 配对被添加为子AP / 重置）时，补齐
// main() 里只在启动时执行且与角色相关的一次性初始化；否则必须重启
// 守护进程才生效。
apply_role_change = function() {
	state.role_ready = false;
	load_config();
	let role = state.cfg.role;
	detect_self();
	if (role == "cap") {
		ban_reload_enabled();
		roam_default_init();
	}
	reconfigure();
	pair_firewall_sync();
	state.role_ready = true;
};

// ---- router-tool relay AP helpers ---------------------------------
// luci-app-router-tool 的中继 AP 模式由前端 enableAp() 写入 network/dhcp/
// firewall/wireless 并生成 ap_state 快照；这里复刻同一流程，便于配对后
// 直接由守护进程下发，而不是只改 ap_mode 开关。
function rt_list(v) {
	if (type(v) == "array") return slice(v);
	if (type(v) == "string" && v != "") return [ v ];
	return [];
}

function rt_sections(cur, config, sectype) {
	let out = [];
	let all = cur.get_all(config) ?? {};
	for (let sid, sec in all)
		if (sec[".type"] == sectype) push(out, { sid, sec });
	return out;
}

function rt_record(rec, cur, config, sid, key) {
	for (let s in rec.created)
		if (s.config == config && s.sid == sid) return;
	for (let o in rec.options)
		if (o.config == config && o.sid == sid && o.key == key) return;
	let old = cur.get(config, sid, key);
	if (old != null) old = json(sprintf("%J", old));
	push(rec.options, {
		config, sid, key, type: cur.get(config, sid), value: old,
	});
}

function rt_set(rec, cur, config, sid, key, value) {
	rt_record(rec, cur, config, sid, key);
	let old = cur.get(config, sid, key);
	if (sprintf("%J", old) == sprintf("%J", value)) return;
	if (value == null) cur.delete(config, sid, key);
	else cur.set(config, sid, key, value);
}

function rt_ensure(rec, cur, config, sectype, sid) {
	let have = cur.get(config, sid);
	if (have != null && have != sectype) return false;
	if (have == null) {
		if (!cur.set(config, sid, sectype)) return false;
		push(rec.created, { config, sid });
	}
	return true;
}

function rt_finish(rec, cur) {
	for (let o in rec.options)
		o.expected = cur.get(o.config, o.sid, o.key);
	for (let c in rec.created) {
		let sec = cur.get_all(c.config, c.sid);
		if (!sec) continue;
		c.type = sec[".type"];
		let vals = {};
		for (let k, v in sec)
			if (substr(k, 0, 1) != ".") vals[k] = v;
		c.values = vals;
	}
	return sprintf("%J", rec);
}

function rt_board_ports(board, name) {
	let net = board.network && board.network[name];
	if (!net) return [];
	return rt_list(net.ports ?? net.device);
}

function rt_run_service(path, args, cb) {
	if (fs.access(path))
		uloop.process(path, args, null, function() { if (cb) cb(); });
	else if (cb) cb();
}

function rt_reload_services() {
	rt_run_service("/etc/init.d/network", [ "reload" ], function() {
		rt_run_service("/etc/init.d/firewall", [ "reload" ], function() {
			rt_run_service("/etc/init.d/odhcpd", [ "reload" ], function() {
				rt_run_service("/etc/init.d/dnsmasq", [ "reload" ], function() {
					rt_run_service("/sbin/wifi", [ "reload" ], null);
				});
			});
		});
	});
}

// 关闭 router-tool 中继 AP 模式并按 ap_state 快照恢复原接口配置。
// 快照由 rt_enable_ap 生成：options 记录被改动前的旧值，created 记录
// 新建的 section。只按快照回滚，不猜测固件默认值。
function rt_disable_ap() {
	let cur = uci.cursor();
	cur.load("router-tool");
	let snap = null;
	try { snap = json(cur.get("router-tool", "main", "ap_state") ?? "null"); } catch (e) {}
	if (type(snap) != "object") return false;

	let cfgs = { network: true, dhcp: true, firewall: true, wireless: true };
	for (let o in snap.options ?? []) cfgs[o.config] = true;
	for (let c in snap.created ?? []) cfgs[c.config] = true;
	for (let c in keys(cfgs)) cur.load(c);

	for (let o in snap.options ?? []) {
		if (o.sid == null || o.key == null) continue;
		if (cur.get(o.config, o.sid) == null) continue;
		if (o.value == null) cur.delete(o.config, o.sid, o.key);
		else cur.set(o.config, o.sid, o.key, o.value);
	}
	for (let c in snap.created ?? []) {
		if (c.sid == null) continue;
		if (cur.get(c.config, c.sid) != null)
			cur.delete(c.config, c.sid);
	}
	if (cur.get("router-tool", "main") == null)
		cur.set("router-tool", "main", "settings");
	cur.set("router-tool", "main", "ap_mode", "0");
	cur.delete("router-tool", "main", "ap_state");

	for (let c in keys(cfgs)) cur.commit(c);
	cur.commit("router-tool");
	rt_reload_services();
	return true;
}

// 记录 lan/wan/wan6 的 DHCP server 配置，退化路径需要一并关闭和恢复，
// 否则子路由会保留自己的 dnsmasq，与主路由在同一二层网段抢答。
function relay_dhcp_snapshot(cur) {
	let map = {};
	cur.foreach("dhcp", "dhcp", function(s) {
		let iface = s.interface ?? s[".name"];
		if (index([ "lan", "wan", "wan6" ], iface) < 0) return;
		let opts = {};
		for (let k in [ "ignore", "dhcpv4", "ra", "dhcpv6", "ndp",
		                "master", "ndproxy_routing" ])
			opts[k] = cur.get("dhcp", s[".name"], k);
		map[s[".name"]] = opts;
	});
	return map;
}

function relay_backup_restore_dhcp(map) {
	if (type(map) != "object") return false;
	let cur = uci.cursor();
	cur.load("dhcp");
	let changed = false;
	for (let sid, opts in map) {
		if (cur.get("dhcp", sid) == null) continue;
		for (let k, v in opts) {
			let old = cur.get("dhcp", sid, k);
			if (v == null) {
				if (old != null) { cur.delete("dhcp", sid, k); changed = true; }
			} else if (sprintf("%J", old) != sprintf("%J", v)) {
				cur.set("dhcp", sid, k, v);
				changed = true;
			}
		}
	}
	if (changed) cur.commit("dhcp");
	return changed;
}

// 无 router-tool 时的退化中继只改 network，按备份恢复这部分字段
function relay_backup_restore_net(map) {
	if (type(map) != "object") return false;
	let cur = uci.cursor();
	cur.load("network");
	let changed = false;
	for (let sid, opts in map) {
		if (cur.get("network", sid) == null) continue;
		for (let k, v in opts) {
			let old = cur.get("network", sid, k);
			if (v == null) {
				if (old != null) { cur.delete("network", sid, k); changed = true; }
			} else if (sprintf("%J", old) != sprintf("%J", v)) {
				cur.set("network", sid, k, v);
				changed = true;
			}
		}
	}
	if (!changed) return true;
	cur.commit("network");
	uloop.process("/etc/init.d/network", [ "reload" ], null, function() {});
	uloop.process("/sbin/wifi", [ "reload" ], null, function() {});
	return true;
}

// 记录配对前的接口状态。kind=router-tool 时快照已由 rt_enable_ap 写进
// /etc/config/router-tool，这里只留一个标记；退化路径必须在改动前调用。
function relay_backup_save(kind) {
	let data = { kind, ts: time() };
	if (kind == "fallback") {
		let cur = uci.cursor();
		cur.load("network");
		cur.load("dhcp");
		let map = {};
		for (let sid, keys in {
			lan: [ "proto", "ipaddr", "netmask", "gateway", "dns",
			       "broadcast", "ip6addr", "ip6gw", "force_link" ],
			wan: [ "proto", "disabled" ],
			wan6: [ "proto", "device", "disabled" ],
		}) {
			if (cur.get("network", sid) == null) continue;
			let opts = {};
			for (let k in keys) opts[k] = cur.get("network", sid, k);
			map[sid] = opts;
		}
		data.network = map;
		data.dhcp = relay_dhcp_snapshot(cur);
	}
	fs.mkdir(ALIAS_DIR);
	fs.writefile(RELAY_BACKUP_PATH, sprintf("%J", data));
}

function rt_enable_ap() {
	let board = {};
	try { board = json(fs.readfile("/etc/board.json") ?? "{}") ?? {}; } catch (e) {}
	if (type(board.network) != "object" || !length(keys(board.network))) {
		try { board = ubusc.call("luci-rpc", "getBoardJSON") ?? {}; } catch (e) {}
	}
	if (type(board.network) != "object" || !length(keys(board.network))) return false;
	let presets = {};
	try { presets = json(fs.readfile("/usr/share/router-tool/auto.json") ?? "{}") ?? {}; } catch (e) {}

	let cur = uci.cursor();
	cur.load("network"); cur.load("dhcp"); cur.load("firewall");
	cur.load("wireless"); cur.load("router-tool");

	let lan_dev = cur.get("network", "lan", "device") ?? "br-lan";
	let bridge_sid = null, bridge_ports = [];
	for (let it in rt_sections(cur, "network", "device")) {
		let sec = it.sec;
		if (sec.name == lan_dev && sec.type == "bridge") {
			bridge_sid = it.sid;
			bridge_ports = rt_list(sec.ports);
			break;
		}
	}
	let bridge_name = bridge_sid ? lan_dev : "br-lan";
	let ports = bridge_sid ? bridge_ports
		: rt_list(board.network.lan?.ports ?? board.network.lan?.device);
	if (lan_dev != bridge_name && index(ports, lan_dev) < 0) push(ports, lan_dev);

	let physical = [];
	for (let name in keys(board.network))
		for (let p in rt_board_ports(board, name))
			if (index(physical, p) < 0) push(physical, p);
	let wan_dev = cur.get("network", "wan", "device");
	if (wan_dev == null || wan_dev == "") {
		let wp = rt_board_ports(board, "wan");
		wan_dev = wp[0] ?? null;
	}
	if (!wan_dev) return false;
	for (let p in physical) if (index(ports, p) < 0) push(ports, p);
	if (index(ports, wan_dev) < 0) push(ports, wan_dev);

	// 复杂 VLAN / switch / 非普通网口拓扑交给原固件手动处理
	if (substr(wan_dev, 0, 1) == "@") return false;
	if (length(rt_sections(cur, "network", "switch")) ||
	    length(rt_sections(cur, "network", "switch_vlan"))) return false;
	for (let it in rt_sections(cur, "network", "bridge-vlan"))
		if (it.sec.device == bridge_name) return false;
	for (let p in ports)
		if (match(p, /[.@:]/) || p == bridge_name || match(p, /^(br-|wlan|phy)/))
			return false;
	for (let it in rt_sections(cur, "network", "device")) {
		if (it.sid == bridge_sid || it.sec.type != "bridge") continue;
		for (let p in ports)
			if (index(rt_list(it.sec.ports), p) >= 0) return false;
	}

	let rec = { version: 1, mode: "ap", options: [], created: [], subnet_done: true };
	let managed = [ "lan", "wan", "wan6" ];
	for (let name in managed)
		if (!rt_ensure(rec, cur, "network", "interface", name)) return false;
	if (bridge_sid == null) {
		if (!rt_ensure(rec, cur, "network", "device", "router_tool_bridge")) return false;
		bridge_sid = "router_tool_bridge";
	}
	rt_set(rec, cur, "network", bridge_sid, "name", bridge_name);
	rt_set(rec, cur, "network", bridge_sid, "type", "bridge");
	rt_set(rec, cur, "network", bridge_sid, "ports", ports);

	rt_set(rec, cur, "network", "wan", "proto", "none");
	rt_set(rec, cur, "network", "wan", "device", null);
	rt_set(rec, cur, "network", "wan", "disabled", "1");
	rt_set(rec, cur, "network", "wan", "auto", "0");

	for (let it in rt_sections(cur, "network", "interface")) {
		if (index(managed, it.sid) >= 0) continue;
		let devs = rt_list(it.sec.device ?? it.sec.ifname), hit = false;
		for (let d in devs) if (index(ports, d) >= 0) hit = true;
		if (!hit) continue;
		rt_set(rec, cur, "network", it.sid, "disabled", "1");
		rt_set(rec, cur, "network", it.sid, "auto", "0");
	}

	let lan_opts = {
		device: bridge_name, proto: "dhcp", ipaddr: null, netmask: null,
		gateway: null, dns: null, ip6addr: null, ip6gw: null,
		ip6assign: null, ip6class: null, ip6ifaceid: null,
		ipv6: "0", delegate: "0", disabled: null, peerdns: "1",
		defaultroute: "1", auto: "1", force_link: "1",
	};
	for (let k, v in lan_opts) rt_set(rec, cur, "network", "lan", k, v);
	let wan6_opts = {
		proto: "dhcpv6", device: bridge_name, reqaddress: "try",
		reqprefix: "no", delegate: "0", defaultroute: "1", peerdns: "1",
		noslaaconly: "0", forceprefix: "0", disabled: null, auto: "1",
	};
	for (let k, v in wan6_opts) rt_set(rec, cur, "network", "wan6", k, v);

	for (let it in rt_sections(cur, "dhcp", "dhcp")) {
		let iface = it.sec.interface ?? it.sid;
		if (index(managed, iface) < 0) continue;
		for (let k, v in {
			ignore: "1", dhcpv4: "disabled", ra: "disabled",
			dhcpv6: "disabled", ndp: "disabled", master: "0",
			ndproxy_routing: null,
		}) rt_set(rec, cur, "dhcp", it.sid, k, v);
	}

	for (let it in rt_sections(cur, "wireless", "wifi-iface")) {
		let mode = it.sec.mode ?? "ap";
		if (mode != "ap" && mode != "ap-wds") continue;
		let out = [], changed = false;
		for (let n in rt_list(it.sec.network)) {
			let x = index([ "wan", "wan6" ], n) >= 0 ? "lan" : n;
			if (index(out, x) < 0) push(out, x);
			if (x != n) changed = true;
		}
		if (changed) rt_set(rec, cur, "wireless", it.sid, "network", out);
	}

	let zones = {};
	for (let it in rt_sections(cur, "firewall", "zone")) {
		if (it.sec.name == "lan" && zones.lan == null) zones.lan = it.sid;
		if (it.sec.name == "wan" && zones.wan == null) zones.wan = it.sid;
	}
	if (zones.lan == null) {
		if (!rt_ensure(rec, cur, "firewall", "zone", "router_tool_lan")) return false;
		zones.lan = "router_tool_lan";
	}
	if (zones.wan == null) {
		if (!rt_ensure(rec, cur, "firewall", "zone", "router_tool_wan")) return false;
		zones.wan = "router_tool_wan";
	}
	for (let it in rt_sections(cur, "firewall", "zone")) {
		let nets = [];
		for (let n in rt_list(it.sec.network))
			if (index(managed, n) < 0) push(nets, n);
		if (it.sid == zones.lan) {
			if (index(nets, "lan") < 0) push(nets, "lan");
			if (index(nets, "wan6") < 0) push(nets, "wan6");
		}
		rt_set(rec, cur, "firewall", it.sid, "network", length(nets) ? nets : null);
	}
	for (let name in [ "lan", "wan" ]) {
		let zone = (presets.firewall && presets.firewall.zones &&
			presets.firewall.zones[name]) || {};
		rt_set(rec, cur, "firewall", zones[name], "name", name);
		for (let k, v in zone) rt_set(rec, cur, "firewall", zones[name], k, v);
		rt_set(rec, cur, "firewall", zones[name], "masq", "0");
	}
	for (let it in rt_sections(cur, "firewall", "defaults"))
		rt_set(rec, cur, "firewall", it.sid, "disable_ipv6", null);

	let fwd = null;
	for (let it in rt_sections(cur, "firewall", "forwarding"))
		if (it.sec.src == "lan" && it.sec.dest == "wan") { fwd = it.sid; break; }
	if (fwd == null) {
		if (!rt_ensure(rec, cur, "firewall", "forwarding", "router_tool_lan_wan")) return false;
		fwd = "router_tool_lan_wan";
	}
	rt_set(rec, cur, "firewall", fwd, "src", "lan");
	rt_set(rec, cur, "firewall", fwd, "dest", "wan");
	rt_set(rec, cur, "firewall", fwd, "enabled", "0");
	rt_set(rec, cur, "firewall", fwd, "family", null);

	let rules = (presets.firewall && presets.firewall.rules) || {};
	for (let name in keys(rules))
		for (let it in rt_sections(cur, "firewall", "rule"))
			if (it.sec.name == name)
				rt_set(rec, cur, "firewall", it.sid, "enabled", "0");

	if (cur.get("router-tool", "main") == null &&
	    !cur.set("router-tool", "main", "settings")) return false;
	let snapshot = rt_finish(rec, cur);
	cur.set("router-tool", "main", "ap_state", snapshot);
	cur.set("router-tool", "main", "ap_mode", "1");

	for (let cfg in [ "network", "dhcp", "firewall", "wireless", "router-tool" ])
		cur.commit(cfg);
	rt_reload_services();
	return true;
}

// 配对成功后把新节点切到中继 AP 模式：优先调用 luci-app-router-tool
// 的“中继AP模式”；没有对应能力时退化为 LAN 走 DHCP、关闭 WAN。
relay_mode_apply = function() {
	if (state.cfg.role != "sap") return false;

	// 1) luci-app-router-tool：复刻它的 enableAp 流程写入中继 AP 配置
	if ((fs.access("/etc/config/router-tool") ||
	     fs.access("/usr/share/luci/menu.d/luci-app-router-tool.json")) &&
	    rt_enable_ap()) {
		// 快照已由 rt_enable_ap 写入 router-tool 配置，这里只留恢复标记
		relay_backup_save("router-tool");
		log("relay: enabled router-tool relay AP mode");
		return true;
	}

	// 2) 退化配置（与图四一致）：LAN 获取 DHCP，WAN 停用，
	//    wan6 作为 DHCPv6 客户端挂在 br-lan 上
	let cur = uci.cursor();
	cur.load("network");
	if (cur.get("network", "lan") == null) return false;
	// 修改前先备份，退出组网时按此恢复
	relay_backup_save("fallback");
	cur.set("network", "lan", "proto", "dhcp");
	// 无线回程时 br-lan 可能没有物理口 carrier；force_link 保证
	// lan 的 DHCP 客户端仍会启动，请求经 WDS 桥接到 CAP。
	cur.set("network", "lan", "force_link", "1");
	for (let k in [ "ipaddr", "netmask", "gateway", "dns",
	                "broadcast", "ip6addr", "ip6gw" ])
		cur.delete("network", "lan", k);
	if (cur.get("network", "wan") != null) {
		cur.set("network", "wan", "proto", "none");
		cur.set("network", "wan", "disabled", "1");
	}
	if (cur.get("network", "wan6") != null) {
		cur.set("network", "wan6", "proto", "dhcpv6");
		cur.set("network", "wan6", "device", "br-lan");
		cur.delete("network", "wan6", "disabled");
	}
	cur.commit("network");

	// 退化路径同样要关掉本机 DHCP server：lan 变成 DHCP 客户端后，
	// 保留 dnsmasq 会和 CAP 在同一二层网段抢答，终端可能拿不到地址。
	let dc = uci.cursor();
	dc.load("dhcp");
	let dchg = false;
	dc.foreach("dhcp", "dhcp", function(s) {
		let iface = s.interface ?? s[".name"];
		if (index([ "lan", "wan", "wan6" ], iface) < 0) return;
		for (let k, v in { ignore: "1", dhcpv4: "disabled", ra: "disabled",
		                   dhcpv6: "disabled", ndp: "disabled", master: "0" }) {
			if ((dc.get("dhcp", s[".name"], k) ?? "") != v) {
				dc.set("dhcp", s[".name"], k, v);
				dchg = true;
			}
		}
	});
	if (dchg) dc.commit("dhcp");
	log("relay: LAN DHCP fallback applied");
	uloop.process("/etc/init.d/network", [ "reload" ], null, function() {
		uloop.process("/etc/init.d/dnsmasq", [ "reload" ], null, function() {
			uloop.process("/etc/init.d/odhcpd", [ "reload" ], null, function() {
				uloop.process("/sbin/wifi", [ "reload" ], null, function() {});
			});
		});
	});
	return true;
};

// SAP 启动/重连时的幂等兜底：旧版本配对、配对后升级或配对时守护进程
// 重启过的子路由可能仍停在静态 lan，需要补跑中继 AP 模式；已经在中继
// AP 模式的只补齐 DHCP server 关闭，避免和 CAP 在同一网段抢答。
sap_relay_ensure = function() {
	if (state.cfg.role != "sap") return false;
	let cur = uci.cursor();
	cur.load("network");
	if (cur.get("network", "lan") == null) return false;
	if ((cur.get("network", "lan", "proto") ?? "") != "dhcp") {
		log("sap: lan is not a dhcp client, re-applying relay AP mode");
		return relay_mode_apply();
	}
	// 无线回程时 br-lan 可能没有物理口 carrier；force_link 让 lan 的
	// DHCP 客户端保持运行，请求经 WDS 桥接到 CAP。
	let net_changed = false;
	if ((cur.get("network", "lan", "force_link") ?? "0") != "1") {
		cur.set("network", "lan", "force_link", "1");
		cur.commit("network");
		net_changed = true;
	}
	let dc = uci.cursor();
	dc.load("dhcp");
	let changed = false;
	dc.foreach("dhcp", "dhcp", function(s) {
		let iface = s.interface ?? s[".name"];
		if (index([ "lan", "wan", "wan6" ], iface) < 0) return;
		for (let k, v in { ignore: "1", dhcpv4: "disabled", ra: "disabled",
		                   dhcpv6: "disabled", ndp: "disabled", master: "0" }) {
			if ((dc.get("dhcp", s[".name"], k) ?? "") != v) {
				dc.set("dhcp", s[".name"], k, v);
				changed = true;
			}
		}
	});
	if (changed) dc.commit("dhcp");
	if (net_changed) {
		log("sap: enabled force_link on lan for wireless backhaul");
		uloop.process("/etc/init.d/network", [ "reload" ], null, function() {
			uloop.process("/etc/init.d/dnsmasq", [ "reload" ], null, function() {
				uloop.process("/etc/init.d/odhcpd", [ "reload" ], null, function() {});
			});
		});
	} else if (changed) {
		uloop.process("/etc/init.d/dnsmasq", [ "reload" ], null, function() {});
		uloop.process("/etc/init.d/odhcpd", [ "reload" ], null, function() {});
	}
	if (changed)
		log("sap: disabled local DHCP server for relay AP mode");
	return net_changed || changed;
};

// 退出组网时恢复配对前的接口状态并关闭中继 AP 模式。
// 只有主路由重置角色 / 删除该子路由（leave 帧或定向 UDP leave）会调用；
// 主路由只是断链、离线重连都不会触发，保持中继 AP 模式继续工作。
relay_mode_restore = function() {
	let raw = null;
	try { raw = json(fs.readfile(RELAY_BACKUP_PATH) ?? "null"); } catch (e) {}
	let ok = false;
	if (type(raw) == "object") {
		if (raw.kind == "router-tool") {
			ok = rt_disable_ap();
		} else if (raw.kind == "fallback") {
			let nok = relay_backup_restore_net(raw.network);
			let dok = relay_backup_restore_dhcp(raw.dhcp);
			ok = nok || dok;
			if (dok) {
				uloop.process("/etc/init.d/dnsmasq", [ "reload" ], null, function() {});
				uloop.process("/etc/init.d/odhcpd", [ "reload" ], null, function() {});
			}
		}
		try { fs.unlink(RELAY_BACKUP_PATH); } catch (e) {}
	}
	if (ok) {
		log("relay: restored pre-pairing interface state");
		return true;
	}

	// 升级前已完成配对、没有备份文件时，只要仍在中继 AP 模式就按快照恢复
	let cur = uci.cursor();
	cur.load("router-tool");
	if (cur.get("router-tool", "main", "ap_mode") == "1" && rt_disable_ap()) {
		log("relay: restored router-tool AP mode from snapshot");
		return true;
	}
	return false;
};

// 插件启用后按默认设置开启漫游：首次启动（从未保存过漫游配置）时，
// 自动选中本机全部主网络 SSID，并按默认 k/v/r 参数下发一次。
// 注意：ucode 的函数声明不做提升，本函数必须定义在 wifi_ifaces /
// member_list / apply_roam_local / applied_kvr 之后。
roam_default_init = function() {
	let cur = uci.cursor();
	cur.load("wifiroam");
	if (int(cur.get("wifiroam", "roam", "config_ver") ?? "0") != 0) return;
	if (cur.get("wifiroam", "roam", "enabled") != "1") return;

	let raw = cur.get("wifiroam", "roam", "ssids");
	if (type(raw) == "array" ? length(raw) > 0 : (raw ?? "") != "") return;

	let ssids = [];
	for (let w in wifi_ifaces())
		if (w.ssid != "" && index(ssids, w.ssid) < 0)
			push(ssids, w.ssid);
	if (!length(ssids)) return;

	cur.set("wifiroam", "roam", "ssids", ssids);
	cur.set("wifiroam", "roam", "config_ver", "1");
	cur.commit("wifiroam");

	let roam = current_roam_cfg();
	apply_roam_local(roam, member_list());
	state.last_apply = {
		ts: time(), ver: roam.config_ver,
		results: [ { ap: state.self.mac, name: state.self.name,
		             ok: true, ver: roam.config_ver,
		             kvr: applied_kvr(roam.ssids) } ],
	};
	log(sprintf("roam defaults enabled for %d SSID(s)", length(ssids)));
};

// 旧版本（<= r8）应用统计/管控的升级清理：删除内核里的 nft 表、dnsmasq
// 的 ipset 段与 UCI 残留，并恢复被旧版本挂起的硬件加速与 NSS ECM。
// 全部操作幂等，没有残留时不会产生任何动作。
function legacy_appctl_cleanup() {
	let dhcp = uci.cursor();
	dhcp.load("dhcp");
	let ipsets = [];
	for (let sid, sec in dhcp.get_all("dhcp") ?? {})
		if (sec[".type"] == "ipset" && substr(sid, 0, 9) == "wifiroam_")
			push(ipsets, sid);
	if (length(ipsets)) {
		for (let sid in ipsets) dhcp.delete("dhcp", sid);
		dhcp.commit("dhcp");
		cmd_output("( /etc/init.d/dnsmasq restart >/dev/null 2>&1 ) &");
	}

	let cur = uci.cursor();
	cur.load("wifiroam");
	let restore_hw = cur.get("wifiroam", "appctl", "hw_suspended") == "1";
	let restore_ecm = cur.get("wifiroam", "appctl", "ecm_suspended") == "1";
	let stale = [];
	for (let sid, sec in cur.get_all("wifiroam") ?? {})
		if (sec[".type"] == "appdev" || sec[".type"] == "appctl")
			push(stale, sid);

	// 先恢复运行态再删除标记；命令失败时标记仍在，下次启动会重试
	if (restore_hw) {
		let fw = uci.cursor();
		fw.load("firewall");
		if (fw.get("firewall", "@defaults[0]") != null) {
			fw.set("firewall", "@defaults[0]", "flow_offloading_hw", "1");
			fw.commit("firewall");
			cmd_output("( /etc/init.d/firewall reload >/dev/null 2>&1 ) &");
		}
	}
	if (restore_ecm && fs.access("/etc/init.d/qca-nss-ecm"))
		cmd_output("( /etc/init.d/qca-nss-ecm start >/dev/null 2>&1 ) &");

	for (let sid in stale) cur.delete("wifiroam", sid);
	if (length(stale)) cur.commit("wifiroam");

	cmd_output("nft delete table inet wifiroam 2>/dev/null");
	for (let f in [ "appstats.json", "feature.cfg", "nft_schema" ]) {
		let path = ALIAS_DIR + "/" + f;
		if (fs.access(path)) fs.unlink(path);
	}
}

function main() {
	srand(time());
	uloop.init();

	ubusc = libubus.connect(null, 60);
	if (!ubusc) {
		log("ubus connect failed");
		exit(1);
	}

	load_config();
	legacy_appctl_cleanup();
	alias_load();
	revoked_load();
	devlist_load();
	state.bh_migrated = backhaul_migrate();
	detect_self();
	// relayd → WDS 迁移后按新方式重新下发（延迟等 wifi 初始化完成）
	if (state.bh_migrated) {
		uloop.timer(8000, function() {
			let bh = current_backhaul_cfg();
			bh.config_ver = (bh.config_ver ?? 0) + 1;
			apply_backhaul_local(bh, state.cfg.role);
		});
	}
	// 启动时兜底：已配对的子路由若仍是静态 lan，补跑中继 AP 模式
	if (state.cfg.role == "sap")
		uloop.timer(5000, sap_relay_ensure);
	pair_firewall_sync();
	ban_load();
	ensure_token();
	// 首次启用插件：按默认设置开启漫游（自动选中本机 SSID）
	roam_default_init();

	setup_udp();
	setup_tcp();

	ubusc.publish("wifiroam", api_obj);

	uloop.interval(HELLO_INTERVAL, send_hello);
	uloop.interval(TICK_INTERVAL, sap_tick);
	uloop.interval(TICK_INTERVAL, sap_report);
	uloop.interval(TICK_INTERVAL, expire_tick);
	uloop.interval(TICK_INTERVAL, backhaul_tick);
	// 回程插拔要「秒级」：1s 轮询桥成员与 carrier，切换只改 STA 是否进桥。
	// 稳态只读 sysfs，不 fork 命令；真正 fork 只在插拔边沿发生。
	uloop.interval(LINK_PROBE_MS, backhaul_link_tick);
	// 开机时尽快判一次：网线与 WDS 同时在线就是环形广播，越早切掉越好
	uloop.timer(4000, backhaul_tick);
	uloop.timer(2000, backhaul_link_tick);
	uloop.interval(STEER_TICK_MS, steer_tick);
	uloop.interval(30000, neighbor_keepalive);
	uloop.interval(TICK_INTERVAL, pin_tick);
	uloop.interval(TICK_INTERVAL, guest_tick);
	uloop.interval(TICK_INTERVAL, ban_tick);
	uloop.interval(TICK_INTERVAL, devlist_tick);
	uloop.interval(TICK_INTERVAL, device_group_refresh);
	uloop.interval(TICK_INTERVAL, function() {
		if (state.cfg.role != "cap") return;
		let cur = local_clients();
		if (state.prev_clients != null)
			diff_events(state.prev_clients, cur, state.self.name);
		state.prev_clients = cur;
		owner_events(cur);
	});

	send_hello();
	log(sprintf("started role=%s", state.cfg.role));
	uloop.run();
}

export const __t = {
	state: state,
	set_time: function(t) { __fake_now = t; },
	set_ubus: function(c) { ubusc = c; },
	set_tcp_srv: function(s) { tcp_srv = s; },
	lan_broadcast: lan_broadcast,
	now_minutes: now_minutes,
	alias_bump: alias_bump,
	compute_owner: compute_owner,
	local_clients: local_clients,
	parse_neigh: parse_neigh,
	parse_neigh_scan: parse_neigh_scan,
	wifi_nr: wifi_nr,
	wifi_ifaces: wifi_ifaces,
	nft_table_lost: nft_table_lost,
	nft_table_exists: nft_table_exists,
	conn_close: conn_close,
	srv_accept: srv_accept,
	srv_rx: srv_rx,
	apply_wifi_local: apply_wifi_local,
	devlist_tick: devlist_tick,
	devlist_live: devlist_live,
	device_group_refresh: device_group_refresh,
	detect_uplink: detect_uplink,
	ban_tick: ban_tick,
	ban_apply: ban_apply,
	guest_tick: guest_tick,
	guest_nft_apply: guest_nft_apply,
	macnorm: macnorm,
	maccolon: maccolon,
	push_event: push_event,
	log: log,
	apply_backhaul_local: apply_backhaul_local,
	backhaul_link_sync: backhaul_link_sync,
	backhaul_sta_bridge: backhaul_sta_bridge,
	backhaul_sta_reauth: backhaul_sta_reauth,
	bh_wired_port: bh_wired_port,
	bh_phys_up: bh_phys_up,
	bh_sta_bridged: bh_sta_bridged,
	bh_quick_ok: bh_quick_ok,
	bh_verify: bh_verify,
	backhaul_link_tick: backhaul_link_tick,
	ethernet_uplink_port: ethernet_uplink_port,
};
