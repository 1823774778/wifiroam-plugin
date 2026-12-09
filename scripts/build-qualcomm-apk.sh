#!/usr/bin/env bash
#
# 只构建 Qualcomm（qualcommax/ipq807x）的 OpenWrt apk 安装包。
#
# 默认使用 OpenWrt 25.12.6 SDK，输出 wifiroam / luci-app-wifiroam /
# luci-i18n-wifiroam-zh-cn / ucode-mod-socket 四个 .apk 文件。
#
# 用法：
#   ./scripts/build-qualcomm-apk.sh
#   TARGET=qualcommax/ipq60xx SDK_URL=... ./scripts/build-qualcomm-apk.sh
#
# 常用环境变量：
#   OPENWRT_VERSION  默认 25.12.6
#   FEED_BRANCH      默认 openwrt-25.12
#   TARGET           默认 qualcommax/ipq807x
#   SDK_URL          完整 SDK 下载地址（默认按版本/目标自动生成）
#   SDK_EXT          默认 zst
#   JOBS             并行编译数，默认 CPU 核心数
#   WORK_DIR         默认 <repo>/build
#   DIST_DIR         默认 <repo>/dist/qualcomm-apk-<target>
#
set -euo pipefail
export GIT_TERMINAL_PROMPT=0

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

OPENWRT_VERSION="${OPENWRT_VERSION:-25.12.6}"
FEED_BRANCH="${FEED_BRANCH:-openwrt-25.12}"
TARGET="${TARGET:-qualcommax/ipq807x}"
TARGET_SLUG="${TARGET//\//-}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/build}"
SDK_DIR="${SDK_DIR:-$WORK_DIR/sdk-$OPENWRT_VERSION-$TARGET_SLUG}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist/qualcomm-apk-$TARGET_SLUG}"
SDK_EXT="${SDK_EXT:-zst}"
SDK_URL="${SDK_URL:-https://downloads.openwrt.org/releases/$OPENWRT_VERSION/targets/$TARGET/openwrt-sdk-$OPENWRT_VERSION-${TARGET_SLUG}_gcc-14.3.0_musl.Linux-x86_64.tar.$SDK_EXT}"
MIRROR_URL="$(printf '%s' "$SDK_URL" | sed 's#https://downloads.openwrt.org#https://mirrors.tuna.tsinghua.edu.cn/openwrt#')"
BUILD_LOG="$WORK_DIR/build.log"

log() {
    printf '\033[1;34m==>\033[0m %s\n' "$*"
}

warn() {
    printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2
}

die() {
    printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2
    exit 1
}

check_host() {
    local missing=()
    local cmd
    for cmd in curl tar git make gcc g++ gawk python3 rsync unzip wget file zip; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ "$SDK_EXT" = "zst" ]; then
        command -v zstd >/dev/null 2>&1 || missing+=(zstd)
    else
        command -v xz >/dev/null 2>&1 || missing+=(xz)
    fi
    if [ "${#missing[@]}" -gt 0 ]; then
        die "缺少构建依赖: ${missing[*]}
请先安装（Ubuntu/Debian）:
  sudo apt-get update
  sudo apt-get install -y build-essential gettext git gawk libncurses-dev libssl-dev \\
    python3 rsync unzip wget file xz-utils zstd zip"
    fi
}

download_sdk() {
    if [ -f "$SDK_DIR/Makefile" ]; then
        log "复用已解压 SDK: $SDK_DIR"
        return
    fi

    mkdir -p "$WORK_DIR"
    local archive="$WORK_DIR/openwrt-sdk-$OPENWRT_VERSION-$TARGET_SLUG.tar.$SDK_EXT"
    local part="$archive.part"
    if [ ! -s "$archive" ]; then
        log "下载 SDK: $SDK_URL"
        rm -f "$part"
        if ! curl -fL --retry 3 --retry-delay 5 --retry-all-errors \
            --connect-timeout 30 --max-time 3600 \
            --speed-limit 1024 --speed-time 60 \
            -o "$part" "$SDK_URL"; then
            warn "官方源下载失败，改用清华镜像"
            rm -f "$part"
            curl -fL --retry 3 --retry-delay 5 --retry-all-errors \
                --connect-timeout 30 --max-time 3600 \
                --speed-limit 1024 --speed-time 60 \
                -o "$part" "$MIRROR_URL"
        fi
        mv -f "$part" "$archive"
    else
        log "复用已下载 SDK: $archive"
    fi

    [ -s "$archive" ] || die "SDK 下载失败: $archive"
    log "解压 SDK 到: $SDK_DIR"
    rm -rf "$SDK_DIR"
    mkdir -p "$SDK_DIR"
    if [ "$SDK_EXT" = "zst" ]; then
        tar --zstd -xf "$archive" -C "$SDK_DIR" --strip-components=1
    else
        tar -xJf "$archive" -C "$SDK_DIR" --strip-components=1
    fi
}

prepare_feeds() {
    cd "$SDK_DIR"
    log "配置 feeds（$FEED_BRANCH）"
    cat > feeds.conf <<EOF
src-git base https://github.com/openwrt/openwrt.git^$FEED_BRANCH
src-git packages https://github.com/openwrt/packages.git^$FEED_BRANCH
src-git luci https://github.com/openwrt/luci.git^$FEED_BRANCH
EOF

    local feed repo
    for feed in base packages luci; do
        case "$feed" in
            base) repo="https://github.com/openwrt/openwrt.git" ;;
            packages) repo="https://github.com/openwrt/packages.git" ;;
            luci) repo="https://github.com/openwrt/luci.git" ;;
        esac
        if [ ! -d "feeds/$feed/.git" ]; then
            log "克隆 feeds/$feed"
            git clone --depth 1 --branch "$FEED_BRANCH" "$repo" "feeds/$feed"
        fi
    done

    ./scripts/feeds update -i || true
    test -f feeds/luci.index || die "feeds 初始化失败：缺少 feeds/luci.index"
}

add_local_packages() {
    cd "$SDK_DIR"
    log "加入本地 wifiroam 包"
    rm -rf package/wifiroam feeds/luci/applications/luci-app-wifiroam
    cp -a "$ROOT_DIR/wifiroam" package/wifiroam
    cp -a "$ROOT_DIR/luci-app-wifiroam" feeds/luci/applications/luci-app-wifiroam

    ./scripts/feeds update -i
    ./scripts/feeds install -f luci-app-wifiroam
    ./scripts/feeds install -a -p luci
    ./scripts/feeds install ucode libmnl libnfnetlink libnetfilter-queue
}

configure_build() {
    cd "$SDK_DIR"
    log "写入 .config"
    cat > .config <<EOF
# CONFIG_ALL is not set
# CONFIG_ALL_KMODS is not set
CONFIG_PACKAGE_wifiroam=m
CONFIG_PACKAGE_luci-app-wifiroam=m
CONFIG_LUCI_LANG_zh_Hans=y
CONFIG_PACKAGE_ucode-mod-socket=m
EOF
    make defconfig
}

build_all() {
    cd "$SDK_DIR"
    : > "$BUILD_LOG"

    build() {
        local target="$1"
        log "编译 $target"
        if ! make -j"$JOBS" "$target" V=s >>"$BUILD_LOG" 2>&1; then
            printf '\n----- 构建日志末尾 -----\n' >&2
            tail -n 200 "$BUILD_LOG" >&2
            die "编译失败: $target"
        fi
    }

    build package/feeds/base/libmnl/compile
    build package/feeds/base/libnfnetlink/compile
    build package/feeds/packages/libnetfilter-queue/compile
    build package/feeds/base/ucode/compile
    build package/wifiroam/compile
    build package/feeds/luci/luci-app-wifiroam/compile
}

collect_packages() {
    cd "$SDK_DIR"
    log "收集 apk 到: $DIST_DIR"
    rm -rf "$DIST_DIR"
    mkdir -p "$DIST_DIR"

    local found=0
    local f
    while IFS= read -r -d '' f; do
        cp -f "$f" "$DIST_DIR/"
        found=$((found + 1))
    done < <(find bin/packages -type f \
        \( -name '*wifiroam*.apk' -o -name 'ucode-mod-socket*.apk' \) -print0)

    if [ "$found" -eq 0 ]; then
        warn "未找到 apk，bin/packages 内容如下："
        find bin/packages -type f | head -n 50 >&2 || true
        die "没有生成 apk。请确认 SDK 版本为 OpenWrt 25.12+（apk 格式）。"
    fi
    if [ "$found" -lt 4 ]; then
        warn "预期 4 个 apk（wifiroam、luci-app-wifiroam、中文语言包、ucode-mod-socket），实际找到 $found 个。"
    fi

    cat > "$DIST_DIR/readme.txt" <<'EOF'
把当前目录下的 apk 上传到路由器同一目录，然后执行：

apk add --allow-untrusted ucode-mod-socket*.apk wifiroam-*.apk luci-app-wifiroam-*.apk luci-i18n-wifiroam-zh-cn-*.apk

说明：SDK 产出的 apk 使用临时密钥签名，必须加 --allow-untrusted，
或先把 SDK 公钥加入 /etc/apk/keys。
EOF

    log "构建完成，产物："
    ls -lh "$DIST_DIR"
}

main() {
    log "目标: $TARGET（apk）"
    log "OpenWrt: $OPENWRT_VERSION，feeds: $FEED_BRANCH"
    check_host
    mkdir -p "$WORK_DIR"
    download_sdk
    prepare_feeds
    add_local_packages
    configure_build
    build_all
    collect_packages
}

main "$@"
