# setip — Linux GeoIP 地区访问限制与端口转发加速工具

`setip` 是一个单文件、交互式的 Linux / Debian 网络安全与中转工具，基于 **nftables** 与 **Nginx Proxy Manager (NPM)**：

- 支持按 **中国 34 个省级行政区**、中国大陆 (`china`)、中国含港澳台 (`cn`) 以及自定义多省合并组（如 `gx_hb_gd`）精准限制本机 / Docker 端口或 NPM 代理域名访问来源。
- 内置 **端口转发加速**（适合 Emby / 媒体服 / 游戏服中转），支持 **TCP / UDP / TCP+UDP**（允许同端口分协议共存）、**域名目标 2-3 秒即时 DNS 试解析与每 5 分钟自动刷新**，并可一键联动 GeoIP 地区访问限制。
- 采用 **缓存优先 + 三模块解耦局部引擎**（防火墙 / 转发 / NPM 独立秒级生效）、**精准 SSH 60 秒回滚防护**、**离线 IP 归属与放行测试** 以及 **nftables 实时命中计数**，兼顾操作效率与生产安全。

---

## 一键安装并运行

```bash
(curl -fsSL https://raw.githubusercontent.com/yellowdking/setip/main/setip.sh -o /usr/local/bin/setip || wget -qO /usr/local/bin/setip https://raw.githubusercontent.com/yellowdking/setip/main/setip.sh) && chmod +x /usr/local/bin/setip && setip
```

安装完成后，日常直接输入 `setip` 即可打开中文交互管理面板。

---

## 核心特性

### 1. 缓存优先秒级局部生效与统一交互心智
- **本地 IP 缓存优先（7 天 TTL）**：防火墙、端口转发与 NPM 三大模块完全解耦。日常增删改规则保存后，脚本统一原地询问 `立即生效至 <受影响模块>？ [Y/n]`——直接回车即可复用本地缓存 **0.3 秒局部生效**（零网络等待，仅在新增未缓存省份时按需补拉），输入 `n` 则暂存以便批量连改；仅全量刷新或每周定时任务（`setip update` / `setip apply --refresh`）才联网更新 IP 库。
- **跨会话真实同步状态**：通过 `.applied_state` 持久化记录防火墙 / 转发 / NPM 三模块的已生效配置指纹，主面板以统一语义徽章真实展示 `● 已生效` / `◐ 待应用` / `○ 关闭` / `○ 无规则`；顶栏同步显示 SSH 端口与当前来访 IP 归属省。
- **表单防错与零刷屏体验**：所有输入自动清洗首尾空格与 Windows 回车符（`\r`）；字段校验失败原地重输不丢失前序步骤；任意步骤输入 `q` 安全取消；34 省列表默认紧凑展示（输入 `?` 展开完整列表）；全部删除操作均带二次确认。

### 2. 中国 34 省简码与多省自动合并
- 支持混用 **1-34 序号** (`20,17,19`)、**2 位拼音简码** (`gx,hb,gd`)、**中文省名及后缀** (`广西壮族自治区，湖北省、广东省`)、**6 位 GB/T 2260 代码** (`450000`) 以及 `china` / `cn`。
- 自动去重保序并生成可读的合并组名（如 `gx_hb_gd`），所有 CIDR 网段在生成规则前自动合并折叠以提升匹配效率。

### 3. 端口转发加速（Emby TCP/UDP + 域名 DDNS 自动刷新 + GeoIP 联动）
- 使用独立内核表 `table ip setip_forward`，精准处理 `fib daddr type local` DNAT（`prerouting priority -110`，为转发流打上专属连接标记 `ct mark` `0x5e710000` 并附带 `counter` 计数）与定向 SNAT/Masquerade（`postrouting priority 110`，仅匹配 `ct mark & 0xffff0000 == 0x5e710000`）；同时在 Docker 环境下自动向 `iptables` 的 `DOCKER-USER` 链（或默认策略为 `DROP` 的 `FORWARD` 链）写入单条 `connmark 0x5e710000/0xffff0000` 双向放行规则，并在 `pf-refresh` 时自动巡检自愈，即使 Docker 将 `FORWARD` 默认策略设为 `DROP` 也能稳定转发，且对容器自身出站流量零干扰。
- 支持 **同端口分协议转发共存**（例如 `8443/tcp` 与 `8443/udp` 分别指向不同目标）、中文规则备注，以及添加域名目标时 **2-3 秒即时 DNS 试解析**（立即拦截拼写错误、仅 AAAA 或 `127.0.0.0/8` / `0.0.0.0` 非法目标并回显当前解析 IP）。
- 自动创建每 5 分钟执行一次的 `setip pf-refresh` 定时任务，仅在域名解析 IP 实际变更时才原子重载 `table ip setip_forward`，零无效抖动。
- 添加或管理端口转发规则时支持 **一键联动 GeoIP 地区限制**（GeoIP 链位于 `priority -150`，先于转发 DNAT `-110` 执行，可直接将中转 Emby 端口限制为仅广西或中国大陆访问）。

### 4. 多重精准 SSH 防锁死与 60 秒回滚防护
- **首条状态放行**：GeoIP 链第一条规则固定为 `ct state established,related accept`，永远不中断当前已建立的 SSH 会话或本机出站回包。
- **实时来源校验**：应用规则前自动检测 `$SSH_CONNECTION` / `$SSH_CLIENT`（含 IPv4-mapped IPv6 `::ffff:` 解包）与本机监听 SSH 端口，若当前客户端 IP 不在放行白名单中，交互模式支持一键加入 `EXTRA_ALLOW` 白名单或中止应用，非交互模式直接中止拦截。
- **双层精准 60 秒失联自动回滚（Dead-Man Switch）**：通过全表字节比对短路与 `ssh_policy_hash` 策略指纹双层判定，**仅当规则覆盖 SSH 端口且 SSH 放行策略实际变更（或防火墙表未加载）时**才触发 60 秒确认倒计时——修改 Emby 转发或其他非 SSH 端口规则绝不误弹回滚确认。
- **防看门狗误杀与半夜定时任务二次锁机**：回滚看门狗使用 `setsid` 脱离会话（防止 `KillUserProcesses=yes` 终止回滚）；超时或中断自动恢复旧规则并记录未确认指纹（`.fw_unconfirmed`），非交互 `setip update` 检测到未确认指纹会自动跳过重载防火墙表（同时正常更新端口转发、NPM 与 IP 缓存），用户重新登录主面板后可按 `r` 一键还原上次确认的防火墙配置（`.fw_last_good.json`，不影响端口转发与 NPM 配置）。

### 5. 零干扰已部署业务、可观测性与离线 IP 测试
- `table inet setip_geoip` 始终采用 `policy accept`，前三条规则为 `ct state established,related accept`、`iifname "lo" accept` 与 `fib daddr type != local accept`，**仅对访问本机的显式配置端口生效**，Docker 容器出站流量及未配置的 Web / 面板 / 容器端口完全不受影响。
- 核心 `nftables` 规则（额外白名单放行、地区与 IPv6 拦截丢弃、DNAT 与 Masquerade）内置零开销 `counter` 命中计数，`setip status` 与菜单 `4` 实时汇总内核 `ip_forward` 状态、`DOCKER-USER` 放行巡检、域名解析 IP 与规则命中包数。
- 内置离线 IP 诊断工具 **`setip test <IP> [端口]`**（及菜单 `4 -> 2`），毫秒级离线查询任意 IP 的归属省份、内网/白名单命中状态，以及各受限端口与 NPM 组的 `ALLOW` / `DROP` 判定结果。
- 禁用开关或清空规则时**立即删除对应的 nftables 表及 `DOCKER-USER` 兼容规则**，绝不留僵死规则；开机自启服务 `setip-geoip.service` 对防火墙与端口转发规则独立容错加载，互不阻断。

### 6. NPM 自动检测、实态校验与短路径引用
- 自动识别 Docker / Podman 的 NPM 容器及其宿主机 `/data` 挂载目录（或原生 Nginx 目录），生成简洁易记的 `.conf` 文件（`china.conf`、`cn.conf`、`gx.conf`、`gx_hb_gd.conf`）。
- 在菜单 **3 -> 4** 添加多省合并自定义组保存后，默认回车即可利用本地缓存秒级生成 `.conf`、重载 Nginx 并单行输出可复制的 `include` 语句（零触碰防火墙与端口转发）。
- 引用清单（菜单 **3 -> 6** 或 `setip npm-list`）实时校验磁盘 `.conf` 存在状态并展示每个文件当前被引用的站点数量；清理陈旧 `.conf` 前自动单次扫描 `proxy_host/*.conf` 等站点配置，仍在被引用的旧文件会保留并发出警告；重载前执行 `nginx -t` 校验并在失败时自动回滚，重载后探测容器内挂载可达性。

---

## 交互菜单与命令行子命令

直接运行 `setip` 进入精简重组后的 **6 项高内聚中文主菜单**（保留 `1` / `2` / `3` 肌肉记忆）：

1. **端口地区限制（防火墙）**：添加 / 修改 / 删除端口地区规则（默认回车快选当前 SSH 端口，支持空格或逗号分隔多端口如 `55822,8096`）、总开关、防火墙策略（IPv6 策略 `drop`/`ignore`、内网放行 `LOCAL_ALLOW` 含 RFC1918 私网/回环/链路本地及 `100.64.0.0/10` Tailscale 等网段、SSH 60 秒回滚开关与超时）
2. **端口转发加速（Emby 等）**：添加 / 修改 / 删除端口转发（TCP / UDP / TCP+UDP、同端口分协议共存、域名 2-3 秒 DNS 试解析、列表直显当前解析 IP）、管理已有转发端口的地区限制、总开关、手动触发 `pf-refresh` 与 5 分钟自动刷新开关（`PF_DNS_CRON`）
3. **NPM 站点地区规则**：开关 NPM、自动检测或手动修改安装目录、一键切换 443 端口策略（`1` NPM 按站点 vs `2` 防火墙全局）、添加 / 修改 / 删除多省合并自定义组、查看 NPM 引用清单与站点引用（原主菜单 4）、全 34 省规则生成开关（`NPM_ALL_PROVINCES`）
4. **状态诊断与 IP 测试**：查看当前详细状态与实时健康诊断（`ip_forward`、`DOCKER-USER`、`counter` 计数与解析 IP）、交互式测试任意 IP 归属省与端口放行结果、查看最近更新与 DNS 日志
5. **同步应用 / 更新 IP 库**（有暂存变更时动态高亮显示如 `[待应用: FW PF]`）：优先复用本地缓存秒级同步配置，或强制联网更新 IP 库并全量同步
6. **全局设置与系统维护**：额外 IPv4 白名单（`EXTRA_ALLOW`，标明防火墙与 NPM 共用，支持空格或逗号分隔）、下载代理（`PROXY`）、IP 库定时自动更新（`ENABLE_CRON` / `CRON_SCHEDULE`）、清理旧规则与历史残留、更新 `setip` 到最新版本（自动绕过缓存下载、原子替换并热重载刷新版本号）、完全卸载 `setip`

> [!TIP]
> 当检测到旧版残留或上次防火墙回滚未确认时，主菜单顶部会醒目提示，支持在主菜单直接输入 `c` 一键清理残留或 `r` 一键还原上次确认的防火墙配置。

### 命令行快捷子命令

```bash
setip                                    # 启动交互式管理菜单
setip apply                              # 更新 IP 库并全量应用防火墙、端口转发与 NPM 规则
setip apply --cache                      # 优先复用本地缓存秒级全量应用（不强制重下 IP 库）
setip apply --fw [--refresh] [--force]   # 仅应用防火墙（默认优先复用本地缓存，可与 --pf/--npm 组合）
setip apply --pf [--force]               # 仅应用端口转发加速（零 IP 下载，不触碰防火墙）
setip apply --npm [--refresh]            # 仅应用 NPM 地区规则（默认优先复用本地缓存）
setip apply --force                      # 跳过 SSH 防锁死拦截强制应用
setip update                             # 强制联网更新 IP 库并全量应用（供 crontab 自动调用）
setip test <IP> [端口]                   # 离线测试指定 IP 的归属省份与端口/NPM 放行判定
setip npm-list                           # 打印 NPM 引用清单与站点引用状态
setip pf-refresh                         # 仅刷新端口转发域名 DNS 解析（IP 变化时才重载并自愈 DOCKER-USER）
setip status                             # 查看规则同步状态、内核转发健康诊断、nftables 计数与最近日志
setip detect-npm                         # 自动检测 NPM 容器与宿主机挂载路径
setip cleanup-legacy                     # 一键清理旧版 geoip_region / geoip_all 残留
setip self-update                        # 检查并更新 setip 到最新版本
setip uninstall --yes                    # 无确认完全卸载 setip
setip --version                          # 查看当前版本号
setip --help                             # 查看帮助信息
```

---

## Emby 端口转发加速实战示例

假设您有一台线路更好的中转 VPS，希望通过中转机 `8096` 端口转发到远端 Emby 服务器 `emby.example.com:8096`，且仅允许 **广西 (`gx`)** 用户访问：

1. 运行 `setip`，选择 **2. 端口转发加速（Emby 等）** -> **1. 添加端口转发规则**：
   - 本机监听端口：输入 `8096`（自动校验不与 SSH 及同协议已有转发冲突）
   - 目标主机：输入 `emby.example.com`（支持 IPv4 或域名，输入域名后会即时执行 2-3 秒 DNS 试解析并回显解析 IP）
   - 目标端口：直接回车默认 `8096`
   - 转发协议：选 `1` (TCP)（如需游戏/QUIC 可选 `2` UDP 或 `3` TCP+UDP，同端口 TCP 与 UDP 可合法共存）
   - 规则备注：输入 `emby`（支持中文备注）
2. 紧接着脚本会询问 `是否同时限制转发端口 8096 的访问地区？ [y/N]`：
   - 输入 `y`，地区输入 `gx`（或 `20` / `广西`），自动联动添加 GeoIP 规则 `gx|8096`。
3. 末尾提示 `立即生效至 端口转发 + 防火墙？ [Y/n]`，直接回车即可秒级生效（无需退回主菜单，若缓存齐全则零网络下载，且因未修改 SSH 策略绝不触发 60 秒 SSH 回滚；也可输入 `n` 暂存，批量修改后再由主菜单 **5** 统一生效）：
   - 自动开启并核验内核 `net.ipv4.ip_forward = 1`（写入独立 `/etc/sysctl.d/99-setip-forward.conf`，绝不覆盖系统其他 sysctl 配置）。
   - 加载 `table inet setip_geoip`（`-150` 过滤非广西来源）与 `table ip setip_forward`（`-110` `fib daddr type local` + `ct mark` + `counter` DNAT 与 `110` 定向 `counter masquerade`），并在 Docker 主机自动同步 `DOCKER-USER` `connmark` 放行规则。
   - 自动配置开机自启服务 `setip-geoip.service` 与每 5 分钟执行一次的 `setip pf-refresh` 域名 IP 监测任务。

流量处理顺序：
```text
客户端 -> [GeoIP prerouting -150] -> [PF DNAT + ct mark prerouting -110] -> [DOCKER-USER connmark ACCEPT] -> [PF masquerade postrouting 110] -> 远端 Emby
```

---

## 34 省级行政区简码对照表

内置全国规则：
- `china`：中国大陆（不含港澳台） -> `china.conf`
- `cn`：中国（含港澳台） -> `cn.conf`

| 序号 | 省份 | 简码 | 6位代码 | 序号 | 省份 | 简码 | 6位代码 |
|---:|---|---|---|---:|---|---|---|
| 1 | 北京 | `bj` | 110000 | 18 | 湖南 | `hn` | 430000 |
| 2 | 天津 | `tj` | 120000 | 19 | 广东 | `gd` | 440000 |
| 3 | 河北 | `he` | 130000 | 20 | 广西 | `gx` | 450000 |
| 4 | 山西 | `sx` | 140000 | 21 | 海南 | `hi` | 460000 |
| 5 | 内蒙古 | `nm` | 150000 | 22 | 重庆 | `cq` | 500000 |
| 6 | 辽宁 | `ln` | 210000 | 23 | 四川 | `sc` | 510000 |
| 7 | 吉林 | `jl` | 220000 | 24 | 贵州 | `gz` | 520000 |
| 8 | 黑龙江 | `hl` | 230000 | 25 | 云南 | `yn` | 530000 |
| 9 | 上海 | `sh` | 310000 | 26 | 西藏 | `xz` | 540000 |
| 10 | 江苏 | `js` | 320000 | 27 | 陕西 | `sn` | 610000 |
| 11 | 浙江 | `zj` | 330000 | 28 | 甘肃 | `gs` | 620000 |
| 12 | 安徽 | `ah` | 340000 | 29 | 青海 | `qh` | 630000 |
| 13 | 福建 | `fj` | 350000 | 30 | 宁夏 | `nx` | 640000 |
| 14 | 江西 | `jx` | 360000 | 31 | 新疆 | `xj` | 650000 |
| 15 | 山东 | `sd` | 370000 | 32 | 台湾 | `tw` | 710000 |
| 16 | 河南 | `ha` | 410000 | 33 | 香港 | `hk` | 810000 |
| 17 | 湖北 | `hb` | 420000 | 34 | 澳门 | `mo` | 820000 |

---

## NPM 面板配置示例

在 Nginx Proxy Manager 后台 -> **Proxy Hosts** -> 编辑目标域名 -> **Advanced** -> **Custom Nginx Configuration** 中填入以下任意一行：

```nginx
# 仅允许中国大陆访问
include /data/geoip/china.conf;

# 仅允许中国（含港澳台）访问
include /data/geoip/cn.conf;

# 仅允许广西单省访问
include /data/geoip/gx.conf;

# 允许自定义多省合并组（例如在菜单中创建的 广西+湖北+广东）
include /data/geoip/gx_hb_gd.conf;
```

> [!IMPORTANT]
> **Cloudflare CDN 注意事项**：若域名开启了 Cloudflare 小黄云（代理模式），Nginx 收到的直连 IP 为 Cloudflare 回源节点 IP，此时直接在 NPM 中使用 `allow/deny` 会误拦正常访客。请在 Nginx 配置 `set_real_ip_from` + `real_ip_header CF-Connecting-IP;` 还原真实客户端 IP，或直接在 Cloudflare WAF 中配置地区放行规则。

---

## 旧版迁移、卸载与源码构建

### 从旧版 `geoip-region` / `geoip-all` 迁移

安装并运行 `setip` 后，主菜单顶部会自动提示检测到的旧版残留。直接执行：

```bash
setip cleanup-legacy
```

或在主菜单按 `c` 一键清理，亦可进入 **6. 全局设置与系统维护** -> **4. 清理旧规则与历史残留**。对于仍在被 NPM 站点引用的旧 6 位 `.conf` 文件（如 `450000.conf`），`setip` 会安全保留并提示您先在 NPM 面板修改为 `gx.conf`。

### 完全卸载

```bash
setip uninstall
```

（自动化场景可使用 `setip uninstall --yes`；非交互模式下未传入 `--yes` 会安全中止）。卸载采用 best-effort 清理：清空 `table inet setip_geoip` 与 `table ip setip_forward`（含 `DOCKER-USER` 中的 `setip-forward` 兼容规则）、移除 `/etc/sysctl.d/99-setip-forward.conf`、停止并删除 `setip-geoip.service`、彻底移除全部 `setip` 定时任务（含带引号路径条目，不误伤用户其他任务）、删除 `/opt/geoip` 与 `/usr/local/bin/setip`。NPM 数据目录中的 `.conf` 文件默认保留以防影响正在引用的反代站点，不再需要时可手动删除；若主机仍存在旧版 `geoip_region` / `geoip_all` nftables 表，卸载时会发出提醒（可在卸载前执行 `setip cleanup-legacy` 清理，或卸载后执行 `nft delete table inet geoip_region` / `geoip_all` 手动清除）。

### 开发者源码构建

仓库采用模块化源码管理（`src/header.sh`、`src/fw_forward.sh`、`src/npm.sh`、`src/ui.sh`、`src/cli.sh`、`src/engine.py`），通过以下命令打包为单文件 `setip.sh`（自动校验 34 省映射表一致性）并运行本地自动化测试：

```bash
python3 scripts/build.py
python3 scripts/build.py --check
bash tests/test_setip.sh
```
