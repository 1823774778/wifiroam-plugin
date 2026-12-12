#!/bin/sh
# 运行离线回归测试。
#
# 依赖：
#   - ucode 解释器。路由器上自带（/usr/bin/ucode）；电脑上没有的话可从
#     https://github.com/jow-/ucode 编译，然后用 UCODE=/路径/ucode 指定。
#   - node（可选）：有就顺带跑前端的行为测试和语法检查。
#
# 用法：sh tests/run.sh          或          UCODE=/path/to/ucode sh tests/run.sh
set -e

DIR=$(cd "$(dirname "$0")" && pwd)
UCODE="${UCODE:-ucode}"

cd "$DIR"
sh ./build_daemon_copy.sh

echo "== daemon regression tests ($UCODE)"
"$UCODE" -S -L "$DIR/mocks" test_daemon.uc

if command -v node >/dev/null 2>&1; then
	echo "== frontend tests (node)"
	node test_frontend.js "$DIR/.."
else
	echo "== frontend tests skipped (node not found)"
fi
