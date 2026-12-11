import re, sys

p = "/workspace/wifiroam/files/wifiroamd.uc"
s = open(p, encoding="utf-8").read()

def cut(start_marker, end_marker, keep_end=True):
    global s
    i = s.index(start_marker)
    j = s.index(end_marker, i)
    s = s[:i] + (end_marker if keep_end else "") + s[j + len(end_marker):]

def rep(old, new, count=1):
    global s
    assert s.count(old) >= count, ("missing", old[:60])
    s = s.replace(old, new, count)

# A. modes
rep('const BACKHAUL_MODES = [ "auto", "mesh", "wds", "relayd" ];',
    'const BACKHAUL_MODES = [ "auto", "mesh", "wds" ];')

# B. backhaul AP repair condition
rep('(bh.active_mode != "wds" && bh.active_mode != "relayd"))',
    'bh.active_mode != "wds")')

# C. remove relayd helper functions
cut("// relayd 配置模板：部分固件的 relayd 包不带 /etc/config/relayd，",
    "function backhaul_caps(force) {")

# D. caps defaults
rep('			relayd: { ok: false, reason: "未检测到无线网卡" },\n', '')
rep('			relayd: { ok: false, reason },\n', '')

# E. relayd capability block
cut("	let relayd_bin = fs.access(\"/etc/init.d/relayd\") ||",
    "	fs.mkdir(ALIAS_DIR);\n	fs.writefile(BACKHAUL_CAPS_PATH, sprintf(\"%J\", caps));\n	return caps;\n}")

# F. mode_ok
rep('	if (mode == "relayd") return caps.caps.relayd.ok;\n', '')

# G. auto selection -> wds
cut("	// 自动模式使用 relayd：WDS 在 ath11k/NSS 等固件上 4addr 数据面",
    "	return \"wired_only\";\n}")
s = s.replace('	return "wired_only";\n}', '''	// 无线回程只保留 WDS：relayd 已移除，mesh 仅保留手动模式。
	if (backhaul_mode_ok(caps, "wds")) return "wds";
	return "wired_only";
}''', 1)

# H. remove backhaul_relay_cleanup + calls
cut("function backhaul_relay_cleanup(cur) {", "// 退出组网：删掉 CAP 下发的无线回程接口与 relayd 残留，回到未配对状态")
rep("	backhaul_relay_cleanup(cur);\n", "")

# I. relayd_missing guard
cut("	} else if (mode != \"wired_only\" && mode == \"relayd\" && role != \"cap\" &&",
    "		return { ok: false, error: \"relayd_missing\", reason: \"未检测到 relayd\" };\n")

# J. relayd apply branch
cut("		} else if (mode == \"relayd\") {", "		}\n		if (ok) {")

# K. relayd_enable on wired
rep('''				// 有线在位时 relayd 没有 master，先禁用，拔线后再启用
				if (mode == "relayd" && wired)
					relayd_enable(false);
''', '')

open(p, "w", encoding="utf-8").write(s)
print("ok")
