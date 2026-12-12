'use strict';

/*
 * Offline regression tests for the wifiroamd.uc changes.
 * The daemon is imported without its main() call and runs against in-memory
 * stubs for ubus / uci / fs / uloop, with a controllable clock.
 */

import { __t as d } from "./daemon_under_test.uc";
import * as fs from "fs";
import * as ubus from "ubus";
import * as uci from "uci";
import * as uloop from "uloop";
import { sha256 } from "digest";

let total = 0, fails = 0;
let snapshot = sprintf("%.J", d.state);
const T0 = 1700000000;

function reset_all() {
	fs.reset();
	ubus.reset();
	uci.reset();
	uloop.reset();
	for (let k in keys(d.state))
		delete d.state[k];
	let copy = json(snapshot);
	for (let k, v in copy)
		d.state[k] = v;
	d.set_time(T0);
	d.set_ubus(ubus.connect());
}

function count_calls(prefix) {
	let n = 0;
	for (let c in fs.get_calls())
		if (index(c, prefix) == 0)
			n++;
	return n;
}

function ok(cond, name, detail) {
	total++;
	if (cond)
		print("PASS  ", name, "\n");
	else {
		fails++;
		print("FAIL  ", name, " -> ", detail ?? "", "\n");
	}
}

function eq(got, want, name) {
	ok(sprintf("%.J", got) == sprintf("%.J", want), name,
	   sprintf("got=%.J want=%.J", got, want));
}

function near(a, b, name) {
	let diff = (a == null || b == null) ? 1e9 : a - b;
	ok(type(a) in [ "int", "double" ] && (diff < 1e-9 && diff > -1e-9), name,
	   sprintf("got=%.J want=%.J", a, b));
}

function section(name) {
	print("\n== ", name, " ==\n");
}

/* one AP interface with one wifi station, plus lease/neigh for it */
let st_rx = 1000, st_tx = 2000;
function wifi_env() {
	st_rx = 1000; st_tx = 2000;
	d.state.brdev = "br-lan";
	d.state.self.mac = "aa:bb:cc:00:00:01";
	d.state.self.ifaces = {};
	ubus.set_handler("network.wireless", "status", function() {
		return {
			radio0: {
				config: { band: "5g" },
				interfaces: [ {
					section: "default_radio0", ifname: "phy0-ap0",
					config: { ssid: "Home", mode: "ap" }
				} ]
			}
		};
	});
	ubus.set_handler("hostapd.phy0-ap0", "get_clients", function() {
		return {
			freq: 5180,
			clients: {
				"aa:bb:cc:00:00:10": {
					signal: -50, connected_time: 100,
					rate: { tx: 7220000, rx: 7220000 }
				}
			}
		};
	});
	fs.set_cmd("iw dev phy0-ap0 station dump", function() {
		return "Station aa:bb:cc:00:00:10 (on phy0-ap0)\n" +
		       "\tinactive time:\t100 ms\n" +
		       "\trx bytes:\t" + st_rx + "\n" +
		       "\ttx bytes:\t" + st_tx + "\n";
	});
	fs.set_file("/tmp/dhcp.leases", "1700003600 aa:bb:cc:00:00:10 192.168.10.50 phone *\n");
	fs.set_cmd("bridge fdb show br br-lan",
		"aa:bb:cc:00:00:20 dev eth0 master br-lan\n" +
		"aa:bb:cc:00:00:11 dev phy0-ap0 master br-lan\n");
	fs.set_cmd("brctl showmacs br-lan", "");
}

/* ---------------------------------------------------------------- cases */

section("lan_broadcast 掩码边界");
reset_all();
eq(d.lan_broadcast("192.168.10.1", 24), "192.168.10.255", "/24");
eq(d.lan_broadcast("192.168.10.1", 16), "192.168.255.255", "/16");
eq(d.lan_broadcast("10.0.0.9", 30), "10.0.0.11", "/30");
eq(d.lan_broadcast("10.0.0.8", 31), "10.0.0.9", "/31");
eq(d.lan_broadcast("192.168.10.1", 0), "255.255.255.255", "/0 -> 受限广播");
eq(d.lan_broadcast("192.168.10.1", 32), "192.168.10.1", "/32 -> 主机地址");
eq(d.lan_broadcast("nope", 24), "255.255.255.255", "非法地址兜底");

section("now_minutes 不再 fork date 进程");
reset_all();
let lt = localtime(T0);
eq(d.now_minutes(), int(lt.hour) * 60 + int(lt.min), "等于被测时钟的本地时分");
eq(length(fs.get_calls()), 0, "没有产生任何子进程");

section("alias 版本号单调递增");
reset_all();
d.state.aliases.ver = T0;
eq(d.alias_bump(), T0 + 1, "同一秒内第一次改动");
eq(d.alias_bump(), T0 + 2, "同一秒内第二次改动仍然递增");
d.set_time(T0 + 100);
eq(d.alias_bump(), T0 + 100, "新的时间点取当前时间");

section("local_clients 扫描缓存");
reset_all();
wifi_env();
let n_gc = ubus.call_count("hostapd.phy0-ap0", "get_clients");
let m1 = d.local_clients();
eq(ubus.call_count("hostapd.phy0-ap0", "get_clients") - n_gc, 1, "首次调用扫描一次");
ok(m1["aabbcc000010"] != null, "无线终端被识别");
eq(m1["aabbcc000010"].ip, "192.168.10.50", "租约补全 IP");
eq(m1["aabbcc000010"].hostname, "phone", "租约补全主机名");
eq(m1["aabbcc000010"].type, "wifi", "无线类型");
eq(m1["aabbcc000020"]?.type, "wired", "有线终端被识别");

let n_neigh = count_calls("ip neigh show dev br-lan");
let m2 = d.local_clients();
eq(ubus.call_count("hostapd.phy0-ap0", "get_clients") - n_gc, 1, "1s 内再次调用不再访问 hostapd");
eq(count_calls("ip neigh show dev br-lan") - n_neigh, 0, "1s 内再次调用不再 fork ip neigh");
ok(m1 != m2, "每次返回独立的顶层表");
m1["aabbcc000099"] = { mac: "AA:BB:CC:00:00:99" };
ok(m2["aabbcc000099"] == null, "向返回表添加条目不会污染缓存");

st_rx = 2000; st_tx = 4000;
d.set_time(T0 + 2);
let m3 = d.local_clients();
eq(ubus.call_count("hostapd.phy0-ap0", "get_clients") - n_gc, 2, "超过 1s 后重新扫描");
near(m3["aabbcc000010"].rx_speed, 0.004, "rx 实时速率按两次采样差分计算");
near(m3["aabbcc000010"].tx_speed, 0.008, "tx 实时速率按两次采样差分计算");

section("设备分组刷新不会把成员终端写进本地缓存");
reset_all();
wifi_env();
d.state.peers["aabbcc000002"] = {
	mac: "AA:BB:CC:00:00:02", name: "sap1", role: "sap",
	last_seen: T0, authed: true, conn: null, chan: null,
	clients: {
		"aabbcc000030": {
			mac: "AA:BB:CC:00:00:30", type: "wifi", ifname: "phy1-ap0",
			ssid: "Home", band: "5g", rssi: -40, connected_time: 5,
			tx_rate: null, rx_rate: null, rx_speed: null, tx_speed: null
		}
	},
	info: { ifaces: {} }
};
d.local_clients();
d.device_group_refresh();
let after = d.local_clients();
ok(after["aabbcc000030"] == null, "成员 AP 的终端没有混入 local_clients()");
let owners = d.compute_owner(after, "aabbcc000001");
eq(owners["aabbcc000030"], "aabbcc000002", "成员终端仍归属成员 AP");

section("parse_neigh 缓存");
reset_all();
d.state.brdev = "br-lan";
fs.set_cmd("ip neigh show dev br-lan", "192.168.10.50 lladdr aa:bb:cc:00:00:10 REACHABLE\n");
eq(d.parse_neigh()["aabbcc000010"]?.ip, "192.168.10.50", "解析邻居表");
d.parse_neigh();
eq(count_calls("ip neigh show dev br-lan"), 1, "1s 内只 fork 一次");
d.set_time(T0 + 2);
d.parse_neigh();
eq(count_calls("ip neigh show dev br-lan"), 2, "超过 1s 后重新读取");

section("wifi_nr 缓存");
reset_all();
wifi_env();
uci.load({ wireless: {
	radio0: { ".type": "wifi-device", band: "5g" },
	default_radio0: { ".type": "wifi-iface", device: "radio0", mode: "ap",
	                  ssid: "Home", encryption: "psk2", disabled: "0" }
} });
let n_nr = 0;
ubus.set_handler("hostapd.phy0-ap0", "rrm_nr_get_own", function() {
	n_nr++;
	return { value: [ "AA:BB:CC:00:00:01", "Home", "aabbcc" ] };
});
let nr1 = d.wifi_nr();
d.wifi_nr();
eq(n_nr, 1, "5s 内只查询一次本机邻居报告");
eq(length(nr1), 1, "返回一个接口的邻居报告");
eq(nr1[0].bssid, "aa:bb:cc:00:00:01", "BSSID 规范化为小写");
push(nr1, { fake: true });
eq(length(d.wifi_nr()), 1, "返回的是列表副本，修改不会污染缓存");
d.set_time(T0 + 6);
d.wifi_nr();
eq(n_nr, 2, "超过 5s 后重新查询");

section("nft 表自愈");
reset_all();
fs.set_cmd("nft list table inet wifiroam_ban", "");
eq(d.nft_table_lost("wifiroam_ban"), true, "表不存在 -> 需要重建");
eq(count_calls("nft list table inet wifiroam_ban"), 1, "检查一次");
d.set_time(T0 + 30);
eq(d.nft_table_lost("wifiroam_ban"), false, "60s 内不重复检查");
eq(count_calls("nft list table inet wifiroam_ban"), 1, "没有额外 fork");
fs.set_cmd("nft list table inet wifiroam_ban", "table inet wifiroam_ban { }");
d.set_time(T0 + 61);
eq(d.nft_table_lost("wifiroam_ban"), false, "表存在 -> 不需要重建");
eq(count_calls("nft list table inet wifiroam_ban"), 2, "60s 后重新检查");

section("ban_tick：规则表丢失后自动重建");
reset_all();
d.state.cfg.role = "cap";
d.state.ban = { enabled: true, list: [], sig: "", active: {} };
d.state.devices = {};
fs.set_cmd("nft list table inet wifiroam_ban", "table inet wifiroam_ban { }");
d.ban_tick();
eq(count_calls("nft -f"), 0, "没有名单时不写规则");
uci.load({ wifiroam: { ban1: { ".type": "ban", enabled: "1", mac: "aa:bb:cc:00:00:10" } } });
d.ban_tick();
eq(count_calls("nft -f"), 1, "出现名单后下发一次规则");
d.set_time(T0 + 10);
d.ban_tick();
eq(count_calls("nft -f"), 1, "名单没变时不重复下发");
/* 模拟 fw4 restart 清空规则集 */
fs.set_cmd("nft list table inet wifiroam_ban", "");
d.set_time(T0 + 70);
d.ban_tick();
eq(count_calls("nft -f"), 2, "表丢失后按名单自动重建");

section("conn_close：断链复位推送标记与等待中的结果");
reset_all();
let disc = 0, closed = 0;
let conn = {
	sock: { close: function() { closed++; } },
	chan: { disconnect: function() { disc++; } },
	mac: "aa:bb:cc:00:00:02", id: 7
};
d.state.conns[7] = conn;
d.state.peers["aabbcc000002"] = {
	conn: conn, chan: conn.chan, authed: true,
	roam_pushing: true, bh_pushing: true, wifi_pushing: true,
	guest_pushing: true, offload_pushing: true, clients: {}
};
d.state.last_apply = { results: [
	{ ap: "AA:BB:CC:00:00:02", ok: null, error: "pending" },
	{ ap: "AA:BB:CC:00:00:03", ok: null, error: "pending" }
] };
d.conn_close(conn);
let p = d.state.peers["aabbcc000002"];
ok(p.authed == false && p.conn == null && p.chan == null, "连接状态被清空");
ok(p.roam_pushing == false && p.bh_pushing == false && p.wifi_pushing == false &&
   p.guest_pushing == false && p.offload_pushing == false, "在途推送标记全部复位");
eq(d.state.last_apply.results[0].ok, false, "该 AP 等待中的结果被结束");
eq(d.state.last_apply.results[0].error, "offline", "错误原因为 offline");
eq(d.state.last_apply.results[1].ok, null, "其它 AP 的结果不受影响");
ok(d.state.conns[7] == null, "连接从登记表移除");
d.conn_close(conn);
eq(disc, 1, "重复关闭只断开一次");
eq(closed, 1, "重复关闭只关闭一次套接字");

section("apply_wifi_local：配置没变时不重启无线");
reset_all();
let wl = {
	radio0: { ".type": "wifi-device", band: "5g", disabled: "0" },
	radio1: { ".type": "wifi-device", band: "2g", disabled: "0" },
	default_radio0: { ".type": "wifi-iface", device: "radio0", mode: "ap",
	                  ssid: "Home", key: "password123", encryption: "psk2" },
	default_radio1: { ".type": "wifi-iface", device: "radio1", mode: "ap",
	                  ssid: "Home", key: "password123", encryption: "psk2" }
};
uci.load({ wireless: wl });
let want = [ { band: "5g", ssid: "Home", key: "password123" },
             { band: "2g", ssid: "Home", key: "password123" } ];
eq(d.apply_wifi_local(want), { ok: true, count: 0 }, "配置未变化: ok 且 0 处写入");
eq(length(uloop.get_procs()), 0, "配置未变化: 不触发 wifi reload");

eq(d.apply_wifi_local([ { band: "5g", ssid: "NewHome", key: "newpass456" },
                        { band: "2g", ssid: "NewHome", key: "newpass456" } ]),
   { ok: true, count: 4 }, "改 SSID 和密码: 两个接口共 4 处写入");
eq(length(uloop.get_procs()), 1, "触发一次 wifi reload");
eq(uci.dump("wireless").default_radio1.ssid, "NewHome", "UCI 已写入新 SSID");
eq(uci.dump("wireless").default_radio0.key, "newpass456", "UCI 已写入新密码");

eq(d.apply_wifi_local([]), { ok: true, count: 0 }, "没有目标配置时保持现状");

reset_all();
uci.load({ wireless: {
	radio1: { ".type": "wifi-device", band: "2g", disabled: "0" },
	cfg_disabled: { ".type": "wifi-iface", device: "radio1", mode: "ap",
	                ssid: "OpenWrt", key: "", encryption: "none", disabled: "1" }
} });
eq(d.apply_wifi_local([ { band: "2g", ssid: "Home", key: "password123" } ]),
   { ok: true, count: 4 }, "被关闭的默认 SSID 接口: 启用+SSID+密码+加密");
eq(length(uloop.get_procs()), 1, "触发一次 wifi reload");
let dw = uci.dump("wireless").cfg_disabled;
eq([ dw.disabled, dw.ssid, dw.key, dw.encryption ], [ "0", "Home", "password123", "psk2" ],
   "UCI 结果正确");

reset_all();
eq(d.apply_wifi_local([ { band: "5g", ssid: "Home", key: "password123" } ]),
   { ok: false, count: 0 }, "没有 AP 接口: ok=false");

section("devlist_tick：没有变化时不写闪存");
reset_all();
wifi_env();
d.devlist_tick();
eq(length(fs.get_writes()), 1, "新终端出现: 落盘一次");
eq(d.state.devices["aabbcc000010"].online, true, "终端在线");
d.set_time(T0 + 70);
d.devlist_tick();
eq(length(fs.get_writes()), 1, "终端保持在线、信息没变: 不写闪存");
d.set_time(T0 + 140);
d.devlist_tick();
eq(length(fs.get_writes()), 1, "连续多个 tick 仍然不写");

fs.set_file("/tmp/dhcp.leases", "1700003600 aa:bb:cc:00:00:10 192.168.10.51 phone *\n");
d.set_time(T0 + 210);
d.devlist_tick();
eq(length(fs.get_writes()), 2, "IP 变化: 写闪存");
eq(d.state.devices["aabbcc000010"].ip, "192.168.10.51", "记录中的 IP 已更新");

d.set_time(T0 + 210 + 600);
d.devlist_tick();
eq(length(fs.get_writes()), 3, "长时间无变化: 每 10 分钟刷新一次最近在线");

ubus.set_handler("hostapd.phy0-ap0", "get_clients", function() { return { clients: {}, freq: 5180 }; });
d.set_time(T0 + 210 + 610);
d.devlist_tick();
eq(d.state.devices["aabbcc000010"].online, false, "终端消失: 标记离线");
eq(d.state.devices["aabbcc000010"].last_offline, T0 + 820, "记录离线时间");
d.set_time(T0 + 880);
d.devlist_tick();
eq(length(fs.get_writes()), 4, "离线翻转: 写闪存");

section("detect_uplink：有线/无线判定与 2s 缓存");
reset_all();
d.state.brdev = "br-lan";
d.state.self.mac = "aa:bb:cc:00:00:02";
uci.load({ wifiroam: { backhaul: { ".type": "backhaul", enabled: "1", mode: "wds",
                               active_mode: "wds", ssid: "wifiroam-bh", key: "bhkey123" } } });
ubus.set_handler("network.wireless", "status", function() {
	return {
		radio0: {
			config: { band: "5g" },
			interfaces: [ {
				section: "wifiroam_bh", ifname: "phy0-sta0",
				config: { mode: "sta", ssid: "wifiroam-bh" }
			} ]
		}
	};
});
fs.set_cmd("iw dev phy0-sta0 link",
	"Connected to aa:bb:cc:00:00:01 (on phy0-sta0)\n" +
	"\tSSID: wifiroam-bh\n\tfreq: 5180\n\tsignal: -42 dBm\n");
/* 判定口径不变：网线在位时 STA 仍保持关联，但已被摘出 br-lan，
   默认路由走 eth0 —— 必须报有线，否则成员表会一直显示「无线」 */
fs.set_cmd("ip route show default", "default via 192.168.10.1 dev eth0 proto static \n");
eq(d.detect_uplink().type, "wired", "网线在位（STA 已关联但未入桥）-> 有线上行");
/* 拔线后 STA 回到 br-lan -> 无线上行，并带出 BSSID / 网关 */
d.set_time(T0 + 3);
fs.set_file("/sys/class/net/br-lan/brif/phy0-sta0", "");
fs.set_cmd("ip route show default", "default via 192.168.10.1 dev br-lan proto static \n");
let up = d.detect_uplink();
eq(up.type, "wireless", "回程 STA 在桥里 -> 无线上行");
eq(up.bssid, "aa:bb:cc:00:00:01", "保留 BSSID");
eq(up.gw, "192.168.10.1", "保留网关信息");
/* 2s 内复用结果：不再 fork ip route */
fs.del_file("/sys/class/net/br-lan/brif/phy0-sta0");
let n_rt = count_calls("ip route show default");
eq(d.detect_uplink().type, "wireless", "2s 内复用上次的上行判断");
eq(count_calls("ip route show default") - n_rt, 0, "2s 内不再 fork ip route");
/* 超过 2s 重新扫描，判定随实际状态更新 */
d.set_time(T0 + 6);
eq(d.detect_uplink().type, "wired", "超过 2s 重新扫描：STA 不在桥里 -> 有线上行");

section("guest_tick：规则表丢失后自动重建");
reset_all();
d.state.cfg.role = "sap";
uci.load({
	wifiroam: { guest: { ".type": "guest", enabled: "1", ssid: "Guest", key: "guestpass",
	                     bandwidth: "0", schedule: "0", start: "08:00", end: "23:00",
	                     allow_lan: "0" } },
	network: { wifiroam_guest_dev: { ".type": "device", name: "br-guest" } },
	firewall: {}
});
fs.set_cmd("nft list table inet wifiroam_guest", "table inet wifiroam_guest { }");
d.guest_tick();
eq(count_calls("nft add table inet wifiroam_guest"), 1, "启用时建一次访客 nft 表");
fs.set_cmd("nft list table inet wifiroam_guest", "");
d.set_time(T0 + 70);
d.guest_tick();
eq(count_calls("nft add table inet wifiroam_guest"), 2, "表丢失后自动重建");
/* 重建出来的规则必须包含 IPv4 与 IPv6 的隔离兜底 */
let guard_v4 = 0, guard_v6 = 0;
for (let c in fs.get_calls()) {
	if (index(c, " guard iifname br-guest ip daddr ") >= 0 && index(c, " drop") >= 0) guard_v4++;
	if (index(c, "meta l3proto ipv6 drop") >= 0) guard_v6++;
}
ok(guard_v4 >= 1, "包含 IPv4 访客->内网 拦截规则");
ok(guard_v6 >= 1, "包含 IPv6 访客->内网 拦截规则");

section("srv_accept：未认证连接上限与超时回收");
reset_all();
let accepted = 0, sock_closed = 0;
d.set_tcp_srv({ accept: function(addr) {
	accepted++;
	if (accepted > 20) return null;
	let me = { n: accepted, close: function() { sock_closed++; } };
	return me;
} });
d.srv_accept();
eq(accepted, 21, "接受 20 个连接后退出循环");
eq(length(keys(d.state.conns)), 20, "超限的 4 个连接先登记，下一轮事件循环再关闭");
let zero_timers = 0;
for (let t in uloop.get_timers())
	if (t.ms == 0) { zero_timers++; t.cb(); }
eq(zero_timers, 4, "超出上限的 4 个连接各安排一次延迟关闭");
eq(length(keys(d.state.conns)), 16, "关闭后保留 16 个未认证连接");
eq(sock_closed, 4, "被拒绝的套接字各关闭一次");
let auth_timers = 0;
for (let t in uloop.get_timers())
	if (t.ms == 30000) auth_timers++;
eq(auth_timers, 16, "保留下来的连接各有 30s 认证超时");
let victim = null;
for (let k, c in d.state.conns) { victim = c; break; }
let vt = null;
for (let t in uloop.get_timers())
	if (t.ms == 30000) { vt = t; break; }
vt.cb();
eq(length(keys(d.state.conns)), 15, "超时未认证的连接被回收");
victim.authed = true;
let vt2 = null;
for (let t in uloop.get_timers())
	if (t.ms == 30000) { vt2 = t; break; }
d.state.conns[victim.id] = victim;
vt2.cb();
ok(d.state.conns[victim.id] == victim, "已认证的连接不受超时影响");

section("srv_rx：同一成员重新认证时关闭旧连接");
reset_all();
d.state.cfg.token = "netsecret";
d.state.cfg.role = "sap";
let reauth_disc = 0, reauth_closed = 0;
function fakeConn(id, nonce) {
	let c = { id: id, authed: false, nonce: nonce, sock: { close: function() { reauth_closed++; } } };
	c.chan = { disconnect: function() { reauth_disc++; }, defer: function() {} };
	d.state.conns[id] = c;
	return c;
}
function authReq(conn, mac) {
	return {
		type: "auth",
		args: { mac: mac, name: "sap1", alias_ver: 0,
		        digest: sha256(d.state.cfg.token + ":" + conn.nonce) },
		reply: function(r) { return r; },
	};
}
let sapmac = "aa:bb:cc:00:00:05";
let c1 = fakeConn(1, "nonce-1");
d.srv_rx(c1, authReq(c1, sapmac));
ok(c1.authed, "第一条连接认证通过");
eq(reauth_disc, 0, "首次认证不会关闭任何连接");
let c2 = fakeConn(2, "nonce-2");
d.srv_rx(c2, authReq(c2, sapmac));
eq(reauth_disc, 1, "同一成员带着新连接重新认证：旧的半开连接被断开");
eq(reauth_closed, 1, "旧连接的套接字被关闭");
ok(c1.closed && !c2.closed, "只有旧连接被关闭");
ok(d.state.conns[1] == null && d.state.conns[2] == c2, "连接表里只保留新连接");
let reauth_p = d.state.peers["aabbcc000005"];
ok(reauth_p != null && reauth_p.conn == c2 && reauth_p.chan == c2.chan, "成员记录指向新连接");
/* 同一条连接重复认证不算重连，不能把正在使用的连接关掉 */
d.srv_rx(c2, authReq(c2, sapmac));
eq(reauth_disc, 1, "同一条连接重复认证：不会断开当前连接");
ok(reauth_p.authed && reauth_p.conn == c2, "成员仍然在线");

section("backhaul：配置没变就不 reload 射频");
function count_procs(prefix) {
	let n = 0;
	for (let p in uloop.get_procs())
		if (index(p.cmd, prefix) == 0) n++;
	return n;
}
function proc_seen(sub) {
	for (let p in uloop.get_procs())
		if (index(sprintf("%s %s", p.cmd, join(" ", p.args ?? [])), sub) >= 0)
			return true;
	return false;
}
reset_all();
d.state.cfg.role = "sap";
d.state.brdev = "br-lan";
uci.load({
	wifiroam: { backhaul: { ".type": "backhaul", enabled: "1", mode: "wds",
	                        active_mode: "wds", ssid: "wifiroam-bh",
	                        key: "bhkey123", band: "5g", channel: "149",
	                        device: "radio0", config_ver: "7" } },
	wireless: {
		radio0: { ".type": "wifi-device", band: "5g", channel: "149", disabled: "0" },
		wifiroam_bh: { ".type": "wifi-iface", device: "radio0", mode: "sta",
		               ssid: "wifiroam-bh", encryption: "psk2+ccmp", key: "bhkey123",
		               network: "lan", wds: "1", disabled: "0" }
	}
});
let bhq = { enabled: true, mode: "wds", active_mode: "wds", ssid: "wifiroam-bh",
            key: "bhkey123", band: "5g", channel: "149", device: "radio0",
            config_ver: 7 };
let r1 = d.apply_backhaul_local(bhq, "sap");
eq(r1.ok, true, "apply 返回成功");
eq(r1.mode, "wds", "模式仍是 wds");
eq(count_procs("/sbin/wifi"), 0, "UCI 与期望一致：不调用 wifi reload");
eq(d.state.backhaul_ver_applied, 7, "仍然记录已应用版本号");
let bh2 = { enabled: true, mode: "wds", active_mode: "wds", ssid: "wifiroam-bh",
            key: "newkey999", band: "5g", channel: "149", device: "radio0",
            config_ver: 8 };
let r2 = d.apply_backhaul_local(bh2, "sap");
eq(r2.ok, true, "改配置后 apply 成功");
eq(count_procs("/sbin/wifi"), 1, "配置变化时只 reload 一次");
eq(uci.dump("wireless").wifiroam_bh.key, "newkey999", "UCI 写入新 key");
eq(d.state.backhaul_ver_applied, 8, "版本号更新");
/* 缺 ssid/key：绝不能把 device 为空的段写进 UCI（hostapd 会直接拆掉回程 AP） */
let before = sprintf("%.J", uci.dump("wireless").wifiroam_bh);
let r3 = d.apply_backhaul_local({ enabled: true, mode: "wds", active_mode: "wds",
                                  ssid: "wifiroam-bh", key: "", band: "5g",
                                  config_ver: 9 }, "sap");
eq(r3.ok, false, "缺 key 时返回失败");
eq(r3.error, "backhaul_incomplete", "错误码是 backhaul_incomplete");
eq(sprintf("%.J", uci.dump("wireless").wifiroam_bh), before, "UCI 段保持原样");
eq(count_procs("/sbin/wifi"), 1, "没有额外 reload");

function bh_env(extra) {
	d.state.cfg.role = "sap";
	d.state.cfg.cap_ip = "192.168.10.1";
	d.state.brdev = "br-lan";
	uci.load({ wifiroam: { backhaul: { ".type": "backhaul", enabled: "1",
	                                   mode: "wds", active_mode: "wds" } } });
	ubus.set_handler("network.wireless", "status", function() {
		return { radio0: { config: { band: "5g" },
			interfaces: [ { section: "wifiroam_bh", ifname: "phy0-sta0",
			                config: { mode: "sta", ssid: "wifiroam-bh" } } ] } };
	});
	ubus.set_handler("network.interface.lan", "status", function() {
		return { "ipv4-address": [ { address: "192.168.10.111", mask: 24 } ] };
	});
	fs.set_file("/sys/class/net/phy0-sta0", "");
	fs.set_file("/sys/class/net/phy0-sta0/phy80211", "");
	fs.set_file("/sbin/ip", "");
	fs.set_cmd("iw dev phy0-sta0 link",
		"Connected to aa:bb:cc:00:00:01 (on phy0-sta0)\n\tSSID: wifiroam-bh\n");
	fs.set_cmd("ping -c 2", "2\n");
}

section("backhaul：有线在位 -> STA 立刻摘桥");
reset_all();
bh_env();
fs.set_file("/sys/class/net/br-lan/brif/phy0-sta0", "");
fs.set_file("/sys/class/net/br-lan/brif/lan1", "");
fs.set_file("/sys/class/net/lan1/carrier", "1");
fs.set_glob("/sys/class/net/br-lan/brif/*", [
	"/sys/class/net/br-lan/brif/phy0-sta0",
	"/sys/class/net/br-lan/brif/lan1" ]);
d.state.bh_wired_port = "lan1";
d.state.bh_mode = "wds";
d.backhaul_link_sync("test");
ok(proc_seen("link set dev phy0-sta0 nomaster"), "网线在位：发出 nomaster");
eq(d.state.bh_mode, "wired", "状态机切到 wired");

section("backhaul：拔线 -> 关联确认后进桥并验证数据面");
reset_all();
bh_env();
fs.set_file("/sys/class/net/br-lan/brif/lan1", "");
fs.set_file("/sys/class/net/lan1/carrier", "0");
fs.set_glob("/sys/class/net/br-lan/brif/*", [
	"/sys/class/net/br-lan/brif/lan1" ]);
d.state.bh_wired_port = "lan1";
d.state.bh_mode = "wired";
d.backhaul_link_sync("test");
ok(proc_seen("link set dev phy0-sta0 master br-lan"), "拔线后把 STA 桥进 br-lan");
eq(d.state.bh_mode, "wired", "验证前还不算切换完成");
ok(length(uloop.get_timers()) > 0, "进桥后安排了数据面验证");
eq(d.state.bh_wired_port, null, "旧有线口已清空");
/* 模拟桥成员生效，再跑验证定时器 */
fs.set_file("/sys/class/net/br-lan/brif/phy0-sta0", "");
let tm = uloop.get_timers()[length(uloop.get_timers()) - 1];
tm.cb();
eq(d.state.bh_mode, "wds", "数据面通：切换完成");

section("backhaul：桥上了但不通 -> 立刻摘桥并重新关联");
reset_all();
bh_env();
fs.set_file("/sys/class/net/br-lan/brif/phy0-sta0", "");
fs.set_file("/sbin/iw", "");
fs.set_cmd("ping -c 2", "0\n");
d.state.bh_mode = "probe";
d.bh_verify("phy0-sta0");
let tm2 = uloop.get_timers()[length(uloop.get_timers()) - 1];
tm2.cb();
ok(proc_seen("link set dev phy0-sta0 nomaster"), "验证失败立刻摘桥（断开环路）");
ok(proc_seen("iw dev phy0-sta0 disconnect"), "并触发重新关联");
eq(d.state.bh_mode, "down", "状态标记为 down");
eq(d.state.bh_cd, 40, "冷却时间翻倍");

section("backhaul：物理口判定与数据面探针");
reset_all();
d.state.brdev = "br-lan";
fs.set_file("/sys/class/net/phy0-sta0", "");
fs.set_file("/sys/class/net/phy0-sta0/phy80211", "");
fs.set_file("/sys/class/net/br-lan/brif/phy0-sta0", "");
fs.set_file("/sys/class/net/br-lan/brif/lan1", "");
fs.set_file("/sys/class/net/br-lan/brif/lan2", "");
fs.set_file("/sys/class/net/br-lan/brif/br-guest", "");
fs.set_file("/sys/class/net/br-guest/wireless", "");
fs.set_file("/sys/class/net/lan1/carrier", "1");
fs.set_file("/sys/class/net/lan2/carrier", "0");
fs.set_glob("/sys/class/net/br-lan/brif/*", [
	"/sys/class/net/br-lan/brif/phy0-sta0",
	"/sys/class/net/br-lan/brif/lan1",
	"/sys/class/net/br-lan/brif/lan2",
	"/sys/class/net/br-lan/brif/br-guest" ]);
eq(d.bh_phys_up("phy0-sta0"), [ "lan1" ],
   "只统计 carrier=1 的物理口，排除回程 STA 与无线 vif");
eq(d.bh_sta_bridged("phy0-sta0"), true, "STA 在桥里");
fs.del_file("/sys/class/net/br-lan/brif/phy0-sta0");
eq(d.bh_sta_bridged("phy0-sta0"), false, "STA 不在桥里");
/* 没有 lan 地址时无法验证，必须返回 null 而不是判失败 */
ubus.set_handler("network.interface.lan", "status", function() { return {}; });
d.state.cfg.cap_ip = "192.168.10.1";
eq(d.bh_quick_ok(), null, "lan 没地址：无法验证，返回 null");
ubus.set_handler("network.interface.lan", "status", function() {
	return { "ipv4-address": [ { address: "192.168.10.111", mask: 24 } ] };
});
fs.set_cmd("ping -c 2", "1\n");
eq(d.bh_quick_ok(), true, "有地址且 ping 通 -> true");
fs.set_cmd("ping -c 2", "0\n");
eq(d.bh_quick_ok(), false, "有地址但 ping 不通 -> false");
fs.set_cmd("ping -c 2", "");
eq(d.bh_quick_ok(), false, "命令异常（空输出）按失败处理");

section("backhaul：有物理口但没确认是上级时，先观测再进桥");
reset_all();
bh_env();
fs.set_file("/sys/class/net/br-lan/brif/lan1", "");
fs.set_file("/sys/class/net/lan1", "");
fs.set_file("/sys/class/net/lan1/carrier", "1");
fs.set_glob("/sys/class/net/br-lan/brif/*", [
	"/sys/class/net/br-lan/brif/lan1" ]);
d.state.peers["dcd87c544a1c"] = { authed: true, info: { role: "cap" } };
fs.set_cmd("bridge -s fdb show br br-lan", "");
fs.set_cmd("ip neigh show", "");
d.backhaul_link_sync("boot");
eq(proc_seen("master br-lan"), false, "有物理口但未确认：先进观测期，不桥");
ok(d.state.bh_unknown != null, "记录了观测起点");
d.set_time(T0 + 7);
d.backhaul_link_sync("boot");
ok(proc_seen("link set dev phy0-sta0 master br-lan"), "观测期满后进桥");
/* FDB 里出现上级 MAC：按有线处理并立刻摘桥 */
fs.set_cmd("bridge fdb show br br-lan",
	"dc:d8:7c:54:4a:1c dev lan1 master br-lan\n");
fs.set_cmd("bridge -s fdb show br br-lan",
	"dc:d8:7c:54:4a:1c dev lan1 master br-lan\n");
d.state.bh_wired_port = null;
d.state.bh_probe_ts = 0;
eq(d.state.bh_wired_port, null, "前提：还没记住有线口");
eq(d.bh_wired_port("phy0-sta0"), "lan1", "FDB 里学到上级 MAC -> 判定有线");
/* 模拟 STA 已被桥进 br-lan（上一步 ip 命令的效果） */
fs.set_file("/sys/class/net/br-lan/brif/phy0-sta0", "");
d.backhaul_link_sync("tick");
ok(proc_seen("nomaster"), "判定有线后立刻摘桥");

section("backhaul：同一个口拔一下再插 -> 用 carrier 直接认定");
reset_all();
d.state.cfg.role = "sap";
d.state.brdev = "br-lan";
fs.set_file("/sys/class/net/br-lan/brif/lan1", "");
fs.set_file("/sys/class/net/br-lan/brif/lan2", "");
fs.set_file("/sys/class/net/lan1", "");
fs.set_file("/sys/class/net/lan2", "");
fs.set_file("/sys/class/net/lan1/carrier", "0");
fs.set_file("/sys/class/net/lan2/carrier", "0");
fs.set_glob("/sys/class/net/br-lan/brif/*", [
	"/sys/class/net/br-lan/brif/lan1",
	"/sys/class/net/br-lan/brif/lan2" ]);
d.state.bh_wired_port = "lan1";
eq(d.bh_wired_port("phy0-sta0"), null, "拔线：判定为没有有线");
eq(d.state.bh_wired_hint, "lan1", "记住原来承载有线的口");
d.set_time(T0 + 3);
fs.set_file("/sys/class/net/lan1/carrier", "1");
eq(d.bh_wired_port("phy0-sta0"), "lan1", "同一个口插回来：立刻认定为有线");
/* 换到另一个口、旧口还插着别的东西时不能靠 hint 猜 */
reset_all();
d.state.brdev = "br-lan";
fs.set_file("/sys/class/net/br-lan/brif/lan1", "");
fs.set_file("/sys/class/net/br-lan/brif/lan2", "");
fs.set_file("/sys/class/net/lan1", "");
fs.set_file("/sys/class/net/lan2", "");
fs.set_file("/sys/class/net/lan1/carrier", "1");
fs.set_file("/sys/class/net/lan2/carrier", "1");
fs.set_glob("/sys/class/net/br-lan/brif/*", [
	"/sys/class/net/br-lan/brif/lan1",
	"/sys/class/net/br-lan/brif/lan2" ]);
d.state.bh_wired_hint = "lan1";
d.state.bh_hint_ts = T0;
fs.set_cmd("bridge fdb show br br-lan", "");
fs.set_cmd("ip neigh show", "");
eq(d.bh_wired_port("phy0-sta0"), null, "两个口都有 carrier 时不靠 hint，回落到 FDB 判定");

print("\n", total - fails, "/", total, " passed", fails ? sprintf(" (%d FAILED)", fails) : "", "\n");
exit(fails ? 1 : 0);
