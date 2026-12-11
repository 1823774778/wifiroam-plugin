# wifiroam

面向 OpenWrt 的多 AP 无缝漫游组网插件，对标 TP-Link EasyMesh 的轻量实现。

`wifiroam` 由两部分组成：后台守护进程 `wifiroamd`（ucode）负责 AP 发现、拓扑聚合、终端跟踪和 802.11k/v/r 配置下发；LuCI 应用 `luci-app-wifiroam` 提供首页（插件服务）、网络拓扑、终端设备、无线设置和高级设置页面。多台刷入本插件的路由器可以自动发现并组网，由主 AP（CAP）统一管理所有子 AP（SAP）的漫游、Wi-Fi、访客网络和回程配置。

## 功能特性

- **自动发现与组网**：设备上电后通过 UDP 广播互相发现，在主 AP 上即可看到新设备并发起配对；支持主 AP（CAP）/ 子 AP（SAP）/ 未组网三种角色，配置一键下发到所有成员 AP。
- **中继 AP 模式自动恢复**：配对时子 AP 切换到中继 AP 模式并保存原接口快照；只有主 AP 重置角色或删除该子 AP 时，才会自动关闭中继 AP 模式并按快照恢复配对前的 LAN/WAN/Wi-Fi 配置。删除记录持久化，子 AP 当时离线、错过通知时重连也会被拒绝并恢复；主 AP 断链、子 AP 离线重连都不会触发恢复，避免无线回程掉线时把网络配置改回未配对状态。
- **网络拓扑可视化**：LuCI 中以树状拓扑展示主路由、子路由和终端设备，内置 101 款路由器型号图片，支持设备厂商 OUI 识别、设备图标、信号强度着色和实时上下行速率。
- **802.11k/v/r 无缝漫游**：集中配置 FT（802.11r）快速切换、FT over DS、802.11k 邻居/信标报告和 802.11v BSS Transition；提供激进/均衡/保守三档 RSSI 引导阈值，并在终端入网稳定后才允许引导，避免乒乓切换；连续引导无果时强制断开一次，防止终端长期粘滞。
- **漫游配置一致性校验**：CAP 下发配置时携带版本号和内容签名，SAP 回报本地实际生效的 k/v/r 状态；配置未确认或版本不一致时在页面明确提示。
- **无线回程（Backhaul）**：默认使用 relayd 中继（主 AP 创建隐藏回程 SSID，子 AP 以客户端方式接入并由 relayd 做二层中继）；WDS/802.11s 保留为手动模式；子 AP 检测到有线连通时自动暂停无线回程，避免二层环路。
- **访客网络**：每台 AP 建立独立访客子网、DHCP 和防火墙隔离区，支持开放/加密、按终端下行限速、允许访问内网的开关以及仅在规定时段开放。
- **应用识别与访问控制**：应用库不再硬编码，默认读取随包安装的 `feature.cfg`（openappfilter 格式，内置 2000+ 应用、11 个分类），也可在 **高级设置 → 应用识别与统计** 中导入自定义 cfg；通过 dnsmasq 域名解析 + nftables 集合，以及 `wifiroam-dpi`（NFQUEUE + TLS/QUIC SNI + cfg 字节特征）在连接首包识别应用；开启应用管控后自动把终端 DNS 重定向到本机，避免私有 DNS 绕过识别。为避免规则膨胀，只为常用应用（默认前 128 个，可在 16–512 间调整）建立逐应用统计，全部应用仍可查看和封禁；支持按终端统计应用使用时长和按应用封禁，以及精准模式与严格模式。独立「应用统计」页面提供应用/设备排行、今日/昨日/7 天视图、按设备应用管控、快速封禁/放行和 CSV 导出。
- **统一 Wi-Fi 设置**：在主 AP 上统一修改 2.4G/5G 的 SSID 与密码，自动同步到所有成员 AP，支持多频段合一。
- **硬件加速开关**：统一开启/关闭 flow offloading，并在应用识别开启时提示二者对统计完整性的影响。
- **终端管理**：终端列表与详情、设备历史、自定义名称/图标/备注、随机 MAC 自动归组与手动拆分、固定 AP（pin）、Wake-on-LAN 唤醒、有线/无线归属和跨 AP 漫游事件日志。
- **定时断网**：按终端设置允许上网的时段与星期，到点自动通过 nftables 封禁并在窗口结束后恢复。
- **开网前检查**：自动检查 wpad 是否支持 802.11r、SSID 分组是否覆盖 2 台以上 AP、加密方式是否一致且支持 FT 等。

### 无线回程：能力探测与自动降级

回程方式由运行时能力决定，自动模式按 **relayd → 仅有线** 选择。WDS 与 802.11s 暂不参与自动选择：WDS 在 ath11k/NSS 一类固件上 4addr 数据面不可靠（关联成功但桥接报文不通），802.11s 创建 mesh vdev 可能返回 `-95 (EOPNOTSUPP)`；WDS 可在界面手动选择，802.11s 仍只支持直接写 `mode=mesh`：

- 探测来源：`iw phy` 的接口模式与接口组合、`/sys/class/ieee80211`、驱动名、wpad 变体、relayd 组件与配置模板。
- 结果缓存到 `/etc/wifiroam/caps.json`；探测规则版本、内核、无线 PHY、驱动名或 wpad/relayd 组件的时间戳变化时自动失效重算，装完 `wpad-mesh`、`relayd` 刷新页面即可生效。
- WDS 要求驱动声明 AP 接口，且 SAP 侧的接口组合支持 AP+STA 并发（不强制要求 AP/VLAN）；ath11k/ath10k 的 4addr 标记为高风险，最终由应用后的数据面自检判定。驱动未上报接口组合信息时也不据此否决 mesh/relayd。
- 界面只列出本机探测可用的方式，不可用的不显示；relayd 不可用时自动退到仅有线。
- 应用后自检（relayd 看 SAP 侧进程与链路；手动 WDS 看链路/station；SAP 的 lan 还需要从 CAP 网段拿到 DHCP 地址）约 60s 内完成，失败会标记该方式不可用，CAP 与 SAP 各自本地降级（拔掉网线的 SAP 已失去 CAP 控制通道，必须自行完成降级），两端按同一优先顺序收敛。
- 无线回程时 br-lan 可能没有物理口 carrier，中继 AP 模式会给 lan 设置 `force_link=1`，自检发现 lan 无地址时还会兜底 `ifup lan` / `ifup wifiroam_bh` 并重启 relayd。
- 有线在位时 SAP 的无线 STA 会被主动暂停，此时不做自检也不判失败；拔线后通过端口 carrier 与 FDB 新鲜度立即恢复，不必等 bridge ageing（默认 300s）；CAP 侧成员全部走有线时同样跳过，避免把「子路由插着网线」误判成无线回程不可用。
- mesh 使用 WPA3-SAE（OpenWrt 的 802.11s 加密兼容表只接受 SAE），由 CAP 固定信道并随回程配置下发，保证两端同信道；手动 WDS 同样由 CAP 固定并下发回程信道；单 radio 设备会复用主 radio，可能触发主 Wi-Fi 短时重启。
- relayd 组件存在但缺少 `/etc/config/relayd` 时会自动生成最小配置模板；手动选择的回程方式不会被能力探测否决，仍会下发并由运行时自检判定。
- 没有无线网卡（如 x86 软路由）时自动判定为仅有线回程。

## 工作原理

```mermaid
flowchart LR
    subgraph CAP[主 AP - CAP]
        D1[wifiroamd]
        L1[LuCI 管理页面]
    end
    subgraph SAP1[子 AP - SAP]
        D2[wifiroamd]
    end
    subgraph SAP2[子 AP - SAP]
        D3[wifiroamd]
    end

    L1 -->|ubus: wifiroam.*| D1
    D1 <-->|UDP 50607 发现/心跳| D2
    D1 <-->|UDP 50607 发现/心跳| D3
    D1 <-->|TCP 50608 控制通道<br/>token + nonce 认证| D2
    D1 <-->|TCP 50608 控制通道<br/>token + nonce 认证| D3
    D1 -->|下发漫游/Wi-Fi/访客/回程配置| D2
    D1 -->|下发漫游/Wi-Fi/访客/回程配置| D3
```

- **发现与心跳**：各设备每 5 秒发送一次 UDP 广播（端口 50607），携带网络 token 摘要用于隔离不同网络；30 秒无心跳判定离线。
- **控制通道**：SAP 主动连接 CAP 的 TCP 50608，使用 `sha256(token + nonce)` 完成认证，之后通过该长连接上报终端、配置状态并接收下发指令。
- **配置落地**：CAP 负责生成漫游/Wi-Fi/访客/回程配置并推送给所有 SAP；SAP 将配置写入 UCI 并重载无线，随后回报签名供 CAP 校验。
- **应用识别**：dnsmasq 将命中域名的 IP 写入 nftables 集合，nft 规则按 `(终端 MAC, 应用 IP 集合)` 统计上下行流量并拦截；对无法通过 DNS 覆盖的直连流量，由 `wifiroam-dpi` 解析 TLS ClientHello / QUIC Initial 中的 SNI 后丢包。

## 目录结构

```
.
├── luci-app-wifiroam/              # LuCI 应用（全部平台无关）
│   ├── Makefile
│   ├── htdocs/luci-static/resources/
│   │   ├── view/wifiroam/          # 首页 / 拓扑 / 终端 / 无线设置 / 高级设置
│   │   └── wifiroam/               # 公共 JS、OUI 库、设备/路由图片、样式
│   ├── po/zh_Hans/                 # 简体中文翻译
│   └── root/usr/share/             # LuCI 菜单与 rpcd ACL
└── wifiroam/                       # 后台守护进程包
    ├── Makefile
    ├── files/
    │   ├── wifiroamd.uc            # 主守护进程（发现、拓扑、漫游、访客、应用管控、断网）
    │   ├── wifiroam.init           # procd 启动脚本
    │   └── wifiroam.config         # 默认 UCI 配置
    └── src/
        └── wifiroam-dpi.c          # NFQUEUE DPI 辅助进程（TLS/QUIC SNI）
```

## 编译

本插件需要作为 OpenWrt 软件包编译。将两个目录放入 OpenWrt 源码树：

```bash
git clone https://github.com/1823774778/wifiroam-plugin.git
cp -r wifiroam-plugin/wifiroam wifiroam-plugin/luci-app-wifiroam <openwrt>/package/
cd <openwrt>
make menuconfig
```

在菜单中选中：

```
Network  -> Wireless -> wifiroam
LuCI     -> Applications -> luci-app-wifiroam
```

也可以作为 feed 使用：

```bash
echo "src-git wifiroam https://github.com/1823774778/wifiroam-plugin.git" >> feeds.conf.default
./scripts/feeds update wifiroam
./scripts/feeds install -a -p wifiroam
```

然后正常编译固件或单独编译 ipk/apk：

```bash
make package/wifiroam/compile V=s
make package/luci-app-wifiroam/compile V=s
```

## GitHub Actions 自动构建

仓库内置 [build-packages.yml](.github/workflows/build-packages.yml)，在 GitHub Actions 页面选择 **Build OpenWrt packages → Run workflow** 即可构建以下 6 组安装包：

| 包格式 | OpenWrt 版本 | 目标平台 | 架构 |
| --- | --- | --- | --- |
| `.ipk` | 24.10.6 | Qualcomm IPQ807x（`qualcommax/ipq807x`） | arm64_cortex-a53 |
| `.ipk` | 24.10.6 | MediaTek Filogic（`mediatek/filogic`） | arm64_cortex-a53 |
| `.ipk` | 24.10.6 | x86/64 | x86_64 |
| `.apk` | 25.12.6 | Qualcomm IPQ807x（`qualcommax/ipq807x`） | arm64_cortex-a53 |
| `.apk` | 25.12.6 | MediaTek Filogic（`mediatek/filogic`） | arm64_cortex-a53 |
| `.apk` | 25.12.6 | x86/64 | x86_64 |

每组会构建以下 4 个包，并作为 Actions Artifact 上传：

| 包名 | 内容 |
| --- | --- |
| `wifiroam` | 守护进程、DPI 辅助进程、init 脚本、默认配置 |
| `luci-app-wifiroam` | LuCI 拓扑、终端、设置与高级设置页面 |
| `luci-i18n-wifiroam-zh-cn` | 简体中文翻译 |
| `ucode-mod-socket` | ucode socket 模块（部分固件源未提供，需要随包安装） |

推送 `v*` 标签时，所有安装包会自动附加到对应的 GitHub Release。

## 安装与使用

1. 安装 `ucode-mod-socket`、`wifiroam`、`luci-app-wifiroam`、`luci-i18n-wifiroam-zh-cn` 四个包，确保使用支持 802.11r 的 `wpad`（完整版，而非 `wpad-basic`）。
2. 登录 LuCI，进入 **组网 → 网络管理 → 首页** 启动插件服务，再进入 **无线设置** 将主路由设置为 **主路由（CAP）**。
3. 其他设备刷入同一固件并接入同一 LAN，在 **组网 → 网络管理 → 高级设置 → 成员 AP** 中发现并配对；子 AP 亦可通过配对请求自动切换为 SAP。
4. 在 **组网 → 网络管理 → 高级设置** 中选择需要启用漫游的 SSID，设置 FT 模式、FT over DS、802.11k/v 和 RSSI 引导阈值，保存并下发。
5. 在 **终端设备** 页查看设备历史、设置别名/分组/固定 AP、远程唤醒或配置定时断网。
6. 在 **组网 → 网络管理 → 应用统计** 页查看概览、应用排行和设备排行；底部设备以圆角胶囊卡片展示当前应用与用量，并提供应用分类占比环图、近 7 天趋势和统一的定时断网管理（全局或选择多台设备）。点击任一设备会弹窗显示详细上网统计（在线时长、上下行总流量、近 7 天图表）、应用使用与封禁操作，支持分页浏览、时间范围切换和 CSV 导出。
7. 在 **组网 → 网络管理 → 高级设置 → 应用识别与统计** 中可导入新的 `feature.cfg` 应用库，并调整逐应用统计的跟踪上限（默认 128，范围 16–512）；保存或导入后立即生效。
8. 在 **组网 → 网络管理 → 无线设置** 中统一修改主网络与访客网络，在 **拓扑** 页查看终端归属和信号。

从 Release 下载对应目标平台的 `wifiroam-<目标>.zip`，解压后得到四个安装包，在解压目录执行：

```bash
# OpenWrt 24.10 / opkg
opkg update
opkg install ./*ucode-mod-socket*.ipk ./*wifiroam*.ipk

# OpenWrt 25.12 / apk（SDK 构建的包使用临时密钥签名）
apk add --allow-untrusted ./*ucode-mod-socket*.apk ./*wifiroam*.apk
```

> `wifiroam` 依赖官方源中的 `libnetfilter-queue`、`libmnl`、`libnfnetlink`，DPI 功能另需 `kmod-nfnetlink-queue`（设备已有则无需安装）；请先执行 `opkg update` / `apk update` 并确保官方软件源可用。GitHub Actions 产出的 apk 使用 SDK 临时密钥签名，设备默认不信任，必须加 `--allow-untrusted` 或先将 SDK 公钥加入 `/etc/apk/keys`。

> 建议 AP 之间使用有线回程；使用无线回程时请确保回程信道干扰可控，子 AP 检测到有线连通后会自动停用无线上行。

## 依赖

- OpenWrt 24.10（opkg/ipk）或 25.12（apk）及以上
- `ucode` 及 `ucode-mod-ubus`、`ucode-mod-uloop`、`ucode-mod-socket`、`ucode-mod-fs`、`ucode-mod-uci`、`ucode-mod-digest`
- `libnetfilter-queue`、`libmnl`、`libnfnetlink`（DPI 进程）；DPI 功能还需要 `kmod-nfnetlink-queue`（可选）
- `relayd`（无线回程中继；已作为 wifiroam 依赖自动安装）
- `wpad`（需包含 802.11r/802.11k/802.11v 支持）
- LuCI（JS 视图模式）

## 配置与数据

| 路径 | 说明 |
| --- | --- |
| `/etc/config/wifiroam` | 守护进程 UCI 配置（角色、token、漫游、回程、访客、应用管控、断网规则） |
| `/etc/wifiroam/aliases.json` | 终端别名、设备分组、固定 AP 记录 |
| `/etc/wifiroam/devices.json` | 终端历史（首次发现、最后在线/离线、归属 AP） |
| `/etc/wifiroam/appstats.json` | 应用使用时长与流量统计 |
| `/tmp/wifiroam/dpi_blocklist` | 应用管控下发给 DPI 进程的封禁表 |
| ubus 对象 `wifiroam` | 提供 `status`、`topology`、`device_history`、`pair`、`wake`、`set_roam`、`ban_set` 等管理接口 |

## 主要 ubus 接口

| 方法 | 说明 |
| --- | --- |
| `status` / `topology` / `device_history` | 守护进程状态、网络拓扑、终端历史 |
| `discover` / `pair` / `unpair` / `set_role` | AP 发现、配对、解除配对与角色设置 |
| `get_roam` / `set_roam` / `precheck` | 漫游配置、下发与开网前检查 |
| `set_alias` / `set_pin` / `ungroup_device` / `wake` | 终端别名、固定 AP、拆分设备组、Wake-on-LAN |
| `appctl_status` / `set_appctl` / `set_app_policy` / `set_app_cfg` | 应用统计、应用管控开关、按终端策略与应用库 cfg 导入 |
| `ban_list` / `set_ban` / `ban_set` / `ban_del` | 定时断网规则与总开关 |
| `get_wifi` / `set_wifi` / `get_guest` / `set_guest` / `get_backhaul` / `set_backhaul` | Wi-Fi、访客网络与无线回程配置 |

## 说明与限制

- 应用识别基于 DNS 与 SNI，加密 DNS（DoH/DoT）或私有协议可能绕过识别；开启应用管控时会暂停硬件 flow offloading 以保证计数完整。
- 访客网络每台 AP 使用独立 `172.16.10.0/24` 子网，跨 AP 漫游时访客会重新获取地址。
- 本插件面向家庭/小型办公多 AP 场景，规模化部署前建议先在目标机型上验证无线驱动对 802.11k/v/r 的支持情况。

## 许可证

[GPL-2.0-or-later](https://www.gnu.org/licenses/old-licenses/gpl-2.0.html)
