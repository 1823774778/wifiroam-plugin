#!/usr/bin/env bash
#
# 同步三个包的发布号，保证安装包文件名一起变化：
#   wifiroam-0.1.0-r<N>.apk
#   luci-app-wifiroam-<N>.apk
#   luci-i18n-wifiroam-zh-cn-<N>.apk
#
# 用法:
#   ./scripts/bump-release.sh        # 当前发布号 +1
#   ./scripts/bump-release.sh 5      # 指定发布号
#
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DAEMON_MK="$ROOT_DIR/wifiroam/Makefile"
LUCI_MK="$ROOT_DIR/luci-app-wifiroam/Makefile"

current="$(sed -n 's/^PKG_RELEASE:=//p' "$DAEMON_MK" | head -n1)"
[[ "$current" =~ ^[0-9]+$ ]] || {
    echo "无法读取 wifiroam/Makefile 中的 PKG_RELEASE" >&2
    exit 1
}

release="${1:-$((current + 1))}"
[[ "$release" =~ ^[1-9][0-9]*$ ]] || {
    echo "发布号必须是正整数: $release" >&2
    exit 1
}

sed -i -E "s/^PKG_RELEASE:=.*/PKG_RELEASE:=${release}/" "$DAEMON_MK"
sed -i -E \
    "s/^PKG_SRC_VERSION:=.*/PKG_SRC_VERSION:=${release}/; s/^PKG_PO_VERSION:=.*/PKG_PO_VERSION:=${release}/" \
    "$LUCI_MK"

echo "发布号已同步为 r${release}:"
echo "  wifiroam-0.1.0-r${release}.apk"
echo "  luci-app-wifiroam-${release}.apk"
echo "  luci-i18n-wifiroam-zh-cn-${release}.apk"
