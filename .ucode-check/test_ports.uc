'use strict';
// 纯字符串夹具：端口映射正则 + 有线口判定（不依赖真实网桥）

function names_from(data) {
	let map = {};
	for (let line in split(data, "\n")) {
		let m = match(line, /^([^ \t]+) \(([0-9]+)\)/);
		if (m) { map[m[2]] = m[1]; continue; }
		m = match(line, /^([0-9]+) \(([^ \t]+)\)/);
		if (m) map[m[1]] = m[2];
	}
	return map;
}

// 旧写法 [^\s] 在 ucode 方括号里是「不是字母 s」，phy0-sta0 必然失败
if (match("phy0-sta0 (7)", /^([^\s]+) \(([0-9]+)\)/) != null) {
	printf("FAIL: 旧正则意外匹配成功\n"); exit(1);
}

let a = names_from("phy0-sta0 (7)\nlan1 (1)\nwan (4)");
let b = names_from("7 (phy0-sta0)\n1 (lan1)\n4 (wan)");
if (a["7"] != "phy0-sta0" || a["4"] != "wan" || b["7"] != "phy0-sta0" || b["4"] != "wan") {
	printf("FAIL: 端口映射\n"); exit(1);
}

function pick(fdb, cap, bh_if) {
	let port = fdb[cap];
	if (!port) return null;
	if (port == bh_if) return null;
	if (match(port, /^[0-9]+$/) != null) return null;
	if (index(port, "phy") == 0 || index(port, "wl") == 0 ||
	    index(port, "vap") == 0 || index(port, "br") == 0)
		return null;
	return port;
}
if (pick({ cap: "lan1" }, "cap", "phy0-sta0") != "lan1") { printf("FAIL: 有线未识别\n"); exit(1); }
if (pick({ cap: "phy0-sta0" }, "cap", "phy0-sta0") != null) { printf("FAIL: STA 口被当有线\n"); exit(1); }
if (pick({ cap: "7" }, "cap", "phy0-sta0") != null) { printf("FAIL: 数字口未跳过\n"); exit(1); }

// 自检失败两次才拉黑：模拟计数
let fail = {};
let mark = function(n) { return int(fail[n] ?? 0) + 1; };
fail.wds = mark("wds");
if (fail.wds < 2) { /* 第一次只重试 */ }
fail.wds = mark("wds");
if (fail.wds != 2) { printf("FAIL: 两次判定\n"); exit(1); }

printf("PASS: 端口映射 / 有线判定 / 两次拉黑 全部通过\n");
