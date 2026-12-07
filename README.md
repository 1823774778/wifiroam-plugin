# wifiroam

面向 OpenWrt 的多 AP 无缝漫游组网插件，对标 TP-Link EasyMesh 的轻量实现。

`wifiroam` 由两部分组成：后台守护进程 `wifiroamd` 负责 AP 发现、拓扑聚合、终端跟踪和 802.11k/v/r 配置下发；LuCI 应用 `luci-app-wifiroam` 提供网络拓扑、终端设备、无线设置和高级设置页面。多台刷入本插件的路由器可以自动发现并组网，由主 AP（CAP）统一管理所有子 AP（SAP）的漫游、Wi-Fi、访客网络和回程配置。

> **当前实现**：守护进程已从 ucode 重写为 Node.js（`DAEMON_VERSION = 5`，ESM，零 npm 依赖）。沙箱内 297 项测试全部通过；真机 ubus、UDP 收发、hostapd 联调和双机漫游仍待验证，详见[说明与限制](#说明与限制)。

## 功能特性

- **自动发现与组网**：设备上电后通过 UDP 广播互相发现，在主 AP 上即可看到新设备并发起配对；支持主 AP（CAP）/ 子 AP（SAP）/ 未组网三种角色，配置一键下发到所有成员 AP。
- **网络拓扑可视化**：LuCI 中以树状拓扑展示主路由、子路由和终端设备，内置 101 款路由器型号图片，支持设备厂商 OUI 识别、设备图标、信号强度着色和实时上下行速率。
- **802.11k/v/r 无缝漫游**：集中配置 FT（802.11r）快速切换、FT over DS、802.11k 邻居/信标报告和 802.11v BSS Transition；提供激进/均衡/保守三档 RSSI 引导阈值，并在终端入网稳定后才允许引导，避免乒乓切换。
- **漫游配置一致性校验**：CAP 下发配置时携带版本号和内容签名，SAP 回报本地实际生效的 k/v/r 状态；配置未确认或版本不一致时在页面明确提示。
- **终端管理**：终端列表与详情、设备历史、自定义名称/图标/备注、设备分组与拆分、固定 AP（pin）、Wake-on-LAN 唤醒、有线/无线归属和跨 AP 漫游事件日志。
- **定时断网**：按终端设置允许上网的时段与星期，到点自动通过 nftables 封禁并在窗口结束后恢复。
- **无线回程（Backhaul）**：主 AP 创建隐藏 WDS 回程 SSID，子 AP 以客户端方式接入；子 AP 检测到有线连通时自动暂停无线回程，避免二层环路。
- **访客网络**：每台 AP 建立独立访客子网、DHCP 和防火墙隔离区，支持开放/加密、按终端下行限速、允许访问内网的开关以及仅在规定时段开放。
- **应用识别与访问控制**：内置 47 个常见应用，通过 dnsmasq 域名解析 + nftables 集合进行免 DPI 识别，并用 `wifiroam-dpi`（NFQUEUE + TLS/QUIC SNI 解析）兜底 HTTPDNS 直连流量；支持按终端统计应用使用时长和按应用封禁。
- **统一 Wi-Fi 设置**：在主 AP 上统一修改 2.4G/5G 的 SSID 与密码，自动同步到所有成员 AP，支持多频段合一。
- **硬件加速开关**：统一开启/关闭 flow offloading，并在应用识别开启时提示二者对统计完整性的影响。
- **开网前检查**：自动检查 wpad 是否支持 802.11r、SSID 分组是否覆盖 2 台以上 AP、加密方式是否一致且支持 FT 等。

## 工作原理

```mermaid
flowchart LR
    subgraph CAP[主 AP - CAP]
        D1[wifiroamd<br/>Node.js]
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
- **应用识别**：dnsmasq 将命中域名的 IP 写入 nftables 集合，nft 规则按 `(终端 MAC, 目标 IP 集合)` 统计和拦截；对无法通过 DNS 覆盖的直连流量，由 `wifiroam-dpi` 解析 TLS ClientHello / QUIC Initial 中的 SNI 后丢包。

## 目录结构

```
.
├── luci-app-wifiroam/              # LuCI 应用
│   ├── Makefile
│   ├── htdocs/luci-static/resources/
│   │   ├── view/wifiroam/          # 拓扑 / 终端 / 无线设置 / 高级设置
│   │   └── wifiroam/               # 公共 JS、OUI 库、设备/路由图片、样式
│   ├── po/zh_Hans/                 # 简体中文翻译
│   └── root/usr/share/             # LuCI 菜单与 rpcd ACL
└── wifiroam/                       # 后台守护进程包
    ├── Makefile
    ├── package.json
    ├── wifiroamd.mjs               # Node.js 入口
    ├── daemon/                     # core / discovery / clients / wifi / guest / policy
    ├── lib/                        # blobmsg / ubus / uci / shell / util / store
    ├── tests/                      # 9 套 node:test 测试（297 用例）
    ├── spec.md                     # 行为规格
    ├── INTERFACE.md                # 基础设施接口
    ├── research-node-ubus.md       # ubus 协议调研
    ├── files/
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

> **Node 运行时**：守护进程需要目标机上的 Node.js 22.23.4。OpenWrt 25.12 feed 中的 `node` 是 host-only/build-only 包，因此 `wifiroam` 没有把 `node` 写进 `DEPENDS`，以免在缺少目标包时直接构建失败。上机前需自行交叉编译 Node 22.23.4 或制作可安装的 `node` target 包，并确保 `node` 在 `PATH` 中。

## 手动部署

不使用 OpenWrt 打包时，可按以下对应关系把文件拷到路由器：

| 仓库文件 | 目标机路径 |
| --- | --- |
| `wifiroam/wifiroamd.mjs` | `/usr/share/wifiroam/wifiroamd.mjs` |
| `wifiroam/daemon/*.mjs` | `/usr/share/wifiroam/daemon/` |
| `wifiroam/lib/*.js` | `/usr/share/wifiroam/lib/` |
| `wifiroam/files/wifiroam.init` | `/etc/init.d/wifiroam`（可执行） |
| `wifiroam/files/wifiroam.config` | `/etc/config/wifiroam` |
| `luci-app-wifiroam/htdocs/**` | `/www/**` |
| `luci-app-wifiroam/root/**` | `/**` |

```bash
node --version          # 应为 v22.23.4
/etc/init.d/wifiroam enable
/etc/init.d/wifiroam start
logread -f              # 看到 wifiroam: started role=... 即启动
```

## 安装与使用

1. 在固件中集成或安装 `wifiroam`、`luci-app-wifiroam` 两个包，并准备好 Node.js 22.23.4 运行时；确保使用支持 802.11r 的 `wpad`（完整版，而非 `wpad-basic`）。
2. 登录 LuCI，进入 **网络管理 → 无线设置**，将主路由设置为 **主路由（CAP）**。
3. 其他设备刷入同一固件并接入同一 LAN，在 **高级设置 → 成员 AP** 中发现并配对；子 AP 亦可通过配对请求自动切换为 SAP。
4. 在 **高级设置** 中选择需要启用漫游的 SSID，设置 FT 模式、FT over DS、802.11k/v 和 RSSI 引导阈值，保存并下发。
5. 在 **终端设备** 页查看设备历史、设置别名/分组/固定 AP、远程唤醒或配置定时断网。
6. 在 **无线设置** 中统一修改主网络与访客网络，在 **拓扑** 页查看终端归属、信号和应用使用情况。

> 建议 AP 之间使用有线回程；使用无线回程时请确保回程信道干扰可控，子 AP 检测到有线连通后会自动停用无线上行。

## 测试

```bash
cd wifiroam
npm test        # 等价于 node --test tests/*.test.mjs
```

当前共 9 套、297 个用例，覆盖基础设施（blobmsg/ubus/uci/shell/util/store）、核心状态机、发现与配对、终端、无线、访客、应用管控、前端 mock 以及一次完整启动流程的模拟集成测试。开发沙箱使用 Node v24 验证通过；目标版本 Node 22.23.4 上仍需重跑。

## 依赖

- OpenWrt 23.05 / 24.10 及以上（同时兼容 opkg 与 apk 包管理器）
- Node.js 22.23.4（需自行提供目标机二进制或 target 包）
- `libnetfilter-queue`、`libmnl`、`libnfnetlink`（DPI 进程）
- `wpad`（需包含 802.11r/802.11k/802.11v 支持）
- LuCI（JS 视图模式）

## 配置与数据

| 路径 | 说明 |
| --- | --- |
| `/etc/config/wifiroam` | 守护进程 UCI 配置（角色、token、漫游、回程、访客、定时断网、应用管控） |
| `/etc/wifiroam/aliases.json` | 终端自定义名称/图标/备注、设备组与固定 AP |
| `/etc/wifiroam/appstats.json` | 应用使用统计 |
| `/tmp/wifiroam/dpi_blocklist` | 应用管控下发给 DPI 进程的封禁表 |
| `/tmp/wifiroam-appctl.nft`、`/tmp/wifiroam-ban.nft` | 应用统计与定时断网的 nft 规则 |
| ubus 对象 `wifiroam` | 提供 `status`、`topology`、`device_history`、`pair`、`set_roam`、`ban_set` 等 31 个管理接口 |

## 说明与限制

- **真机待验证**：真实 `ubusd` 互通、UDP 50607 实机收发、hostapd/无线配置下发、双机配对与漫游、Node 22.23.4 下重跑全部测试、固件集成与开机自启，均尚未在路由器上完成验收。
- **Node 运行时**：官方 feed 没有可直接安装到目标机的 `node` 包；解决目标机 Node 二进制之前，本项目只能在开发机/沙箱中运行测试。
- 应用识别基于 DNS 与 SNI，加密 DNS（DoH/DoT）或私有协议可能绕过识别；开启应用管控时会暂停硬件 flow offloading 以保证计数完整。
- 访客网络每台 AP 使用独立 `172.16.10.0/24` 子网，跨 AP 漫游时访客会重新获取地址。
- 本插件面向家庭/小型办公多 AP 场景，规模化部署前建议先在目标机型上验证无线驱动对 802.11k/v/r 的支持情况。
- 早期 ucode 版本（`wifiroamd.uc`，`DAEMON_VERSION = 3`）已被本 JS 重写版替换，可在 Git 历史中查看。

## 许可证

[GPL-2.0-or-later](https://www.gnu.org/licenses/old-licenses/gpl-2.0.html)
