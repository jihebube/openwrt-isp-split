# openwrt-isp-split

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](LICENSE)

让 OpenWrt 多宽带路由器**自动按运营商选线**：访问电信 IP 走电信宽带，访问联通 IP 走联通宽带，避免跨网绕行和高延迟。

基于 **mwan3-nft**（原生 nftables 版 mwan3），每天自动更新国内运营商 IP 段，提供 LuCI 网页管理界面和命令行工具。

```text
访问电信网段  ->  电信宽带（wan1）
访问联通网段  ->  联通宽带（wan2）
访问移动网段  ->  可指定任意线路
其余 / 海外   ->  走 mwan3 原有默认策略
```

| 状态页（浅色） | 状态页（深色） |
|---|---|
| ![状态页-浅色](docs/images/overview-desktop-light.png) | ![状态页-深色](docs/images/overview-desktop-dark.png) |

## 核心特性

- **按运营商自动分流**：使用 nftables 集合承载上万条国内运营商网段，只有每个连接的首包做匹配，稳态性能损耗极低。
- **双源自动校验，宁可旧不可错**：默认使用 `china-operator-ip`（主源）+ `ispip.clang.cn`（校验源）每日交叉比对，差异超阈值自动拒绝更新并保留旧数据。
- **多线路 DNS & 域名/网段钉线**：让每条宽带用各自运营商的 DNS，减少 CDN 跨网调度；个别网站或 PCDN 网段可手动强制走指定线路。
- **安全可回滚**：提供环境体检（`doctor`）、净机骨架引导（`bootstrap`）、修改前预演（`plan` / `check`）和一键卸载清理。
<!-- lc:begin -->
- **线路体检（可选）**：查看每条宽带的出口类型、四段延迟（DNS/建连/TLS/首字节）、NAT 状态与归属地评分。
<!-- lc:end -->

---

## 一、安装前准备（必看）

在安装前，请先确认你的路由器满足以下条件：

1. **系统**：OpenWrt 23.05+（基于 `firewall4` / nftables，包括 ImmortalWrt、Kwrt 等衍生固件），建议内存 ≥ 128 MB。
2. **必须安装 nftables 版 mwan3（3.6.0+）**：
   * OpenWrt 24.10 及以下官方源里的 `mwan3` 通常是 **iptables 旧版，无法使用**。
   * Kwrt 等源里提供 `mwan3-nft`，也可以从 [dl12345/mwan3 releases](https://github.com/dl12345/mwan3/releases) 获取 nft 版。
3. **必备组件**：`nftables`、`curl`（LuCI 页面为可选组件）。
<!-- lc:begin -->
4. **可选组件**：`socat`（仅「线路体检」里的 STUN 探测使用；缺失会自动降级，不影响分流）。
<!-- lc:end -->

SSH 登录路由器后，跑这一条命令自查 mwan3 是否合格：

```sh
grep -c render_config_ipsets /lib/mwan3/mwan3.sh
```

* 结果 **≥ 1**：符合要求，可以继续安装。
* 结果 **0** 或提示文件不存在：请先换成 `mwan3-nft`（3.6.0+）再安装本插件。

| 平台 | 验证状态 |
|---|---|
| OpenWrt / Kwrt 25.12（x86_64） | ✅ 完整验证（双 PPPoE 长期运行 + 自动回归） |
| OpenWrt 24.10（x86_64） | ⚠️ 官方源无 `mwan3-nft`，需自行编译或升级到 25.12 |
| ARM / MIPS 软路由（MT7981、IPQ 等） | ⚠️ 理论兼容（纯 shell + awk），欢迎实测反馈 |

---

## 二、安装插件

### 方式 1：一键在线安装（推荐，最省事）

SSH 登录路由器（root），直接运行：

```sh
# 默认（GitHub raw）
curl -fsSL https://raw.githubusercontent.com/jihebube/openwrt-isp-split/main/scripts/install-online.sh | sh
```

如果国内访问 `raw.githubusercontent.com` 不通，改用 jsDelivr 镜像：

```sh
curl -fsSL https://cdn.jsdelivr.net/gh/jihebube/openwrt-isp-split@main/scripts/install-online.sh | sh
```

没有 `curl` 时把 `curl -fsSL` 换成 `wget -qO-`。脚本会自动识别架构与包管理器（apk/opkg）、下载最新 Release、校验 `SHA256SUMS` 并完成安装（包含主程序、LuCI 界面和每日自动更新）。

<details>
<summary><b>展开查看其他安装方式（apk/opkg feed、iStore、离线包、指定版本）</b></summary>

#### 1）标准软件源（feed）

**OpenWrt 25.12+（apk）**（未签名 feed，需带 `--allow-untrusted`）：

```sh
echo 'https://cdn.jsdelivr.net/gh/jihebube/openwrt-isp-split@feed/apk/packages.adb' >> /etc/apk/repositories.d/customfeeds.list
apk update
apk add --allow-untrusted isp-split luci-app-isp-split
```

**OpenWrt 24.10 及以下（opkg）**：

```sh
echo 'src/gz isp-split https://cdn.jsdelivr.net/gh/jihebube/openwrt-isp-split@feed' >> /etc/opkg/customfeeds.conf
opkg update
opkg install isp-split luci-app-isp-split
```

> 以上用 `cdn.jsdelivr.net` 镜像；若刚发版遇到缓存延迟，可换成 `raw.githubusercontent.com/jihebube/openwrt-isp-split/feed`。

#### 2）iStoreOS 手动安装

1. 打开 iStore → **手动安装**
2. 依次粘贴 [Release 页面](https://github.com/jihebube/openwrt-isp-split/releases/latest) 里 `isp-split_*_all.ipk` 和 `luci-app-isp-split_*_all.ipk` 的直链
3. 刷新网页，进入 **网络 → 运营商分流**

#### 3）离线包手动安装

从 [Releases](https://github.com/jihebube/openwrt-isp-split/releases/latest) 下载 `isp-split-<版本>.tar.gz` 后：

```sh
mkdir -p /tmp/isp && tar -xzf /tmp/isp-split-*.tar.gz -C /tmp/isp
sh /tmp/isp/isp-split-*/scripts/install.sh --all
```

#### 4）升级、装旧版与常用环境变量

* **升级**：重新运行一键安装脚本即可，`/etc/isp-split.conf` 会自动保留；升级后在浏览器按 `Ctrl-F5` 强刷。
* **安装指定版本**（只写版本号，不带 `v`）：
  ```sh
  curl -fsSL https://raw.githubusercontent.com/jihebube/openwrt-isp-split/main/scripts/install-online.sh | ISP_VER=0.5.0 sh
  ```
* 常用环境变量：`ISP_BASE`（替换 Release 下载前缀）、`ISP_INSECURE=1`（老固件缺证书时临时跳过 TLS）、`ISP_DRY_RUN=1`（只打印 URL 不安装）。

</details>

---

## 三、快速上手（首次使用）

安装完成后，有 **网页引导** 和 **命令行** 两种方式，二选一即可。

### 方式 A：LuCI 网页引导（推荐新手）

打开路由器后台 → **网络 → 运营商分流 → 引导**，按页面提示完成：

1. **环境检查**：自动检查 mwan3-nft 是否就绪、DNS 53 端口占用、TUN 默认路由接管、标记位段冲突等常见坑。有红色阻断项时先按提示处理。
2. **认领你的宽带**：直接选择「哪条宽带是电信 / 联通 / 移动」，点「保存宽带分配」即写入 mwan3（只补缺失项，不覆盖已有手动配置）。
<!-- lc:begin -->
   拿不准哪条是哪家？点卡片右上角「先测各线路归属 →」进入 **线路体检**，查看每条宽带的出口类型与延迟。
<!-- lc:end -->
3. **一键启用**：首次启动且本地还没有 IP 库时，勾选确认后点 **「立即下载并启用」**（下载数据、写入规则并重载 mwan3，短暂断流 1–3 秒）；已有数据时可用「仅应用本地数据」先预演再启用。

| 第 1 步：环境检查 | 第 2 步：认领你的宽带 |
|---|---|
| ![向导-环境检查](docs/images/wizard-step0.png) | ![向导-认领你的宽带](docs/images/wizard-step2-confirm.png) |

### 方式 B：命令行快速开始

```sh
# 1. 先做只读体检，确认没有会让分流失效的冲突
isp-split doctor

# 2. 若是全新机器、mwan3 里还没有策略，先补骨架（不加 --apply 只预演）
isp-split bootstrap
isp-split bootstrap --apply

# 3. 把运营商策略绑定到你的宽带接口（也可去掉参数交互选择）
isp-split init --bind wan_only=wan1 --bind wanb_only=wan2 --assume-yes

# 4. 下载 IP 库、写入规则并生效（会重载 mwan3，短暂断流 1-3 秒）
isp-split sync

# 5. 检查分流效果与规则状态
isp-split status
isp-split verify
```

> 默认每天凌晨 **04:17** 自动执行 `isp-split refresh` 更新 IP 库（仅更新数据，不改 mwan3 配置）。

### 卸载

```sh
sh scripts/install.sh --uninstall
# 或
isp-split uninstall
```

卸载会调用统一清理脚本 `teardown.sh`，还原 mwan3 与 dnsmasq 改动、移除计数器、定时任务、配置与 LuCI 页面。如需保留历史配置备份，可加 `--keep-conf-bak`。

---

## 四、常用配置示例

主配置文件位于 `/etc/isp-split.conf`，一般通过 **网络 → 运营商分流 → 配置** 网页编辑即可（支持保存前预检）。核心字段如下：

```sh
# 运营商 -> mwan3 策略映射（格式：源名:集合名:策略名:启用1/停用0）
ISP_TABLE="
chinatelecom:isp_tel:wan_only:1
unicom_cnc:isp_uni:wanb_only:1
"

# 每条线路对应的运营商 DNS
DNS_TABLE="wan_only:223.5.5.5 wanb_only:119.29.29.29"

# 把指定域名钉到某条线路（适合 CDN 调度不准的站点）
DOMAIN_SPLIT="bilivideo.com:wanb_only"

# 手动补段（每次 fetch 后自动重新合并，优先级高于公共段表）
IP_SPLIT="110.250.0.0/16:wanb_only"
```

![配置页](docs/images/config-desktop-light.png)

<!-- lc:begin -->
**隐私开关（线路体检）**：默认会把各 WAN 的出口公网 IP 发给第三方查询归属地（仅发送出口 IP，不发内网信息）。如需关闭：

```sh
LINE_CHECK_GEO=0     # 仅关闭归属地查询
LINE_CHECK_ENABLE=0  # 完全停用线路体检探测
```

关闭归属地只停止归属地查询；出口 IP 回显、STUN 与延迟探测仍会按配置的服务器发出。
<!-- lc:end -->

完整字段（含双数据源 `ISP_SOURCES`、`DNS_MODE`、`IP_LIST_DIR` 等）请见 [docs/CONFIGURATION.md](docs/CONFIGURATION.md)。

---

## 五、常用命令速查

| 命令 | 说明 |
|---|---|
| `isp-split doctor` | 环境体检（只读；加 `--json` 输出结构化结果） |
| `isp-split bootstrap [--apply] [--rollback]` | 净机补充 / 撤销 mwan3 骨架（默认只预演） |
| `isp-split init` | 为 ISP 策略绑定宽带接口 |
| `isp-split plan` / `check` / `selftest` | 三级预检（预演 / 干跑 / 独立表实测） |
| `isp-split sync` | 下载数据 + 写规则 + 刷入 nftables（首次部署用） |
| `isp-split refresh` | 仅更新 IP 数据并刷新集合（日常定时任务用） |
| `isp-split status` / `health` | 查看各集合命中流量 / 数据源与线路健康度 |
| `isp-split verify` / `dns` | 核对规则渲染 / 重建多线路 DNS 片段 |
| `isp-split suggest` | 根据兜底流量分析缺口，给出补段建议（只读） |
<!-- lc:begin -->
| `isp-split linecheck` | 线路体检（出口类型、四段延迟、NAT 与评分） |
<!-- lc:end -->
| `isp-split rollback` / `uninstall` | 回滚数据 / 完整卸载并还原系统改动 |

---

## 六、工作原理

```text
准备阶段：yfgao 主源（clang 校验源做交叉验证）
        -> 区间化合并 -> 按优先级差集（互斥化）-> 最小 CIDR -> nftables 集合

运行阶段：数据包进入 -> 命中 @isp_* 集合 -> 跳转 mwan3 策略链打标
        -> ip rule 选择路由表 -> 从对应宽带出口发出
```

* 每个连接只有**首包**经过匹配链，后续包直接由 conntrack 恢复标记。
* 与代理共存：代理流量（如 OpenClash）通常在更早的优先级打标，与本插件的掩码判断互斥；本插件只分流**直连流量**。

---

## 七、与 iKuai（爱快）对比

| 能力 | iKuai | 本项目 |
|---|---|---|
| 运营商 IP 段分流 | ✅ | ✅ 默认 4 类主流运营商（可扩展至 10 类），每日自动更新 |
| 多线路 DNS | ✅ | ✅ 支持 `bind` / `mark` 双模式 |
| 域名 / 设备钉线 | ✅ | ✅ `DOMAIN_SPLIT` + mwan3 源地址规则 |
| 网段补段 + 缺口建议 | ❌ | ✅ `IP_SPLIT` 自动合并 + `isp-split suggest` |
| 预演 / 灰度 / 双源校验 | 部分 | ✅ 三级预检 + 双源 Jaccard 校验 + 一键卸载 |
<!-- lc:begin -->
| 线路体检 / NAT 判定 | 部分 | ✅ 五态 NAT、四段延迟、可解释评分（不做 NAT1–4 细分） |
<!-- lc:end -->
| 源码可审计 | ❌ | ✅ MITNC-1.0，纯 shell + awk |
| DPI 应用识别选线 | ✅ | ❌ 见下方说明 |

**真实差距说明**：本插件只按运营商 IP 段分流，不做应用层 DPI 识别（特征库需要持续维护，且 DPI 多包识别与首包路由打标在时序上冲突）。替代方式是把常用大流量站点的 CDN 域名加入 `DOMAIN_SPLIT` 钉线，配合 mwan3 按设备分线。

---

## 八、已知限制与安全提醒

1. **不兼容 OpenClash fake-ip 模式**：fake-ip 返回的是假 IP（`198.18.0.0/15`），导致无法按真实运营商 IP 匹配；请改用 redir-host 模式。
2. **仅处理直连流量**：代理流量的出口由代理软件自身决定。
3. **修改 mwan3 后需重跑**：在 LuCI 里保存过 mwan3 配置后，请重新执行 `isp-split wire && isp-split apply`。
4. **数据源误差**：IP 段来自公开 BGP/WHOIS 记录，个别骨干网或家宽 PCDN 地址可能归类不准，可用 `IP_SPLIT` 手动补段。
5. **权限边界**：LuCI ACL 的 `write` 权限允许以 root 执行任意 `isp-split` 子命令，默认仅授予 root，切勿分配给受限账号。详情见 [docs/SECURITY.md](docs/SECURITY.md)。
<!-- lc:begin -->
6. **NAT 判定说明**：线路体检仅区分「公网 / 锥形 / 对称或多出口 / CGNAT / 未知」五态，不做 NAT1–4 细分。
<!-- lc:end -->

---

## 九、更多文档

| 文档 | 内容 |
|---|---|
<!-- lc:begin -->
| [docs/CONFIGURATION.md](docs/CONFIGURATION.md) | 全部配置项详解（策略映射、多数据源、DNS、补段、线路体检） |
<!-- lc:end -->
| [docs/DESIGN.md](docs/DESIGN.md) | 架构设计、数据管线与代理共存原理 |
| [docs/DIAGNOSIS.md](docs/DIAGNOSIS.md) | 兜底流量增长排查与只读对账 |
| [docs/SECURITY.md](docs/SECURITY.md) | 安全模型与 LuCI ACL 边界 |
| [docs/BUILDING.md](docs/BUILDING.md) | 构建 ipk / apk 与发布说明 |
| [docs/FIRMWARE.md](docs/FIRMWARE.md) | 编译进自编译固件（buildroot / ImageBuilder） |

---

## 十、交流群与反馈

**QQ 群：`850358416`** —— 使用问题 / 经验交流欢迎进群。

* **Bug 与平台适配**：请提 [GitHub Issue](https://github.com/jihebube/openwrt-isp-split/issues)，并尽量附上 `sh tools/router-preflight.sh` 输出、`nft --version` 与内存大小。
* **PR 规范**：shell 请保持 busybox ash 兼容（避免 bash 专属语法），改动后跑 `sh tools/selftest.sh`。

| 项目 | 作用 |
|---|---|
| [OpenWrt](https://openwrt.org) & [LuCI](https://github.com/openwrt/luci) | 运行时框架与 Web 界面基础 |
| [dl12345/mwan3](https://github.com/dl12345/mwan3)（mwan3-nft） | 核心基石：原生 nftables 多 WAN 策略路由 |
| [gaoyifan/china-operator-ip](https://github.com/gaoyifan/china-operator-ip) | 默认主数据源（MIT，每日自动更新） |
| [ispip.clang.cn](https://ispip.clang.cn)（[@clangcn](https://github.com/clangcn/everyday-update-cn-isp-ip)） | 默认校验数据源，用于交叉校验 |
| [felixonmars/dnsmasq-china-list](https://github.com/felixonmars/dnsmasq-china-list) | 外部域名清单格式兼容参考 |
| [misakaio/chnroutes2](https://github.com/misakaio/chnroutes2) | 可选 `audit` 角色数据源 |

## 许可

本仓库代码采用 [MITNC-1.0](LICENSE)（MIT + NO CLAUDE：除 Anthropic PBC 及其关联方外，授权与 MIT 相同；因排除单一主体，按 OSD 属 source-available，非 OSI 认可的开源协议）。

第三方数据源许可红线：

| 源 | 许可 | 是否允许打包分发 |
|---|---|---|
| [gaoyifan/china-operator-ip](https://github.com/gaoyifan/china-operator-ip)（默认主源） | MIT | ✅ 可随固件 / ipk 分发 |
| [ispip.clang.cn](https://ispip.clang.cn)（默认校验源） | 无明确开源许可（仅免责声明） | ❌ 严禁打包，仅运行时下载 |

请勿将设备运行时抓取的 `/etc/isp-split/data/*.txt` 重新打包分发。
