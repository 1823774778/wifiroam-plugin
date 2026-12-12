#!/bin/sh
# 生成离线测试用的守护进程副本：
#   - 去掉末尾的 main(); 调用（测试里不启动事件循环）
#   - 把 time() 换成可控的假时钟
#   - 追加 export_block.uc，导出被测函数
# 用法：sh tests/build_daemon_copy.sh
set -e

DIR=$(cd "$(dirname "$0")" && pwd)
SRC="$DIR/../wifiroam/files/wifiroamd.uc"
OUT="$DIR/daemon_under_test.uc"

# 以最后一条 import 语句为分界：之前原样保留，之后是正文
LAST=$(grep -n '^import ' "$SRC" | tail -n 1 | cut -d: -f1)
[ -n "$LAST" ] || { echo "no import statement found in $SRC" >&2; exit 1; }

{
	sed -n "1,${LAST}p" "$SRC"
	echo
	echo "// ---- test harness: controllable clock ----"
	echo "let __fake_now = 1700000000;"
	echo "let time = function() { return __fake_now; };"
	echo
	sed -n "$((LAST + 1)),\$p" "$SRC" | sed '/^main();[[:space:]]*$/d'
	cat "$DIR/export_block.uc"
} > "$OUT"

echo "generated $OUT"
