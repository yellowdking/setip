# setip — Linux GeoIP 地区访问限制与端口转发加速工具

`setip` 是一个单文件、交互式的 Linux / Debian 网络安全与中转工具，基于 **nftables** 与 **Nginx Proxy Manager (NPM)**：

- 支持按 **中国 34 个省级行政区**、中国大陆 (`china`)、中国含港澳台 (`cn`) 以及自定义多省合并组（如 `gx_hb_gd`）精准限制本机 / Docker 端口或 NPM 代理域名访问来源。
- 内置 **端口转发加速**（适合 Emby / 媒体服 / 游戏服中转），支持 **TCP / UDP / TCP+UDP**、**域名目标 DDNS 每 5 分钟自动刷新**，并可一键联动 GeoIP 地区访问限制。
- 严格遵循 **零干扰已部署业务与 Docker 端口**、**多重 SSH 防锁死保护** 原则，安全可控。

---

## 一键安装并运行

```bash
(curl -fsSL https://raw.githubusercontent.com/yellowdking/setip/main/setip.sh -o /usr/local/bin/setip || wget -qO /usr/local/bin/setip https://raw.githubusercontent.com/yellowdking/setip/main/setip.sh) && chmod +x /usr/local/bin/setip && setip
```

安装完成后，日常直接输入 `setip` 即可打开中文交互管理面板。

---

## 核心特性

### 1. 中国 34 省简码与多省自动合并
- 支持混用 **1-34 序号** (`20,17,19`)、**2 位拼音简码** (`gx,hb,gd`)、**中文省名及后缀** (`广西壮族自治区，湖北省、广东省`)、**6 位 GB/T 2260 代码** (`450000`) 以及 `china` / `cn`。
- 自动去重保序并生成可读的合并组名（如 `gx_hb_gd`），所有 CIDR 网段在生成规则前自动合并折叠以提升匹配效率。

### 2. 端口转发加速（Emby TCP/UDP + 域名 DDNS 自动刷新 + GeoIP 联动）
- 使用独立内核表 `table ip setip_forward`，精准处理 `fib daddr type local` DNAT（`prerouting priority -110`，为转发流打上专属连接标记 `ct mark` `0x5e710000`）与定向 SNAT/Masquerade（`postrouting priority 110`，仅匹配 `ct mark & 0xffff0000 == 0x5e710000`）；同时在 Docker 环境下自动向 `iptables` 的 `DOCKER-USER` 链（或默认策略为 `DROP` 的 `FORWARD` 链）写入单条 `connmark 0x5e710000/0xffff0000` 双向放行规则，即使 Docker 将 `FORWARD` 默认策略设为 `DROP` 也能稳定转发，且对容器自身出站流量零干扰。
- 支持填写 **IPv4 或域名目标**（如 `emby.example.com:8096`）：自动创建每 5 分钟执行一次的 `setip pf-refresh` 定时任务，仅在域名解析 IP 实际变更时才原子重载 `table ip setip_forward`，零无效抖动。
- 添加端口转发规则时支持 **一键联动 GeoIP 地区限制**（GeoIP 链位于 `priority -150`，先于转发 DNAT `-110` 执行，可直接将中转 Emby 端口限制为仅广西或中国大陆访问）。

### 3. 多重 SSH 防锁死保护
- **首条状态放行**：GeoIP 链第一条规则固定为 `ct state established,related accept`，永远不中断当前已建立的 SSH 会话或本机出站回包。
- **实时来源校验**：应用规则前自动检测 `$SSH_CONNECTION` / `$SSH_CLIENT` 与本机监听 SSH 端口，若当前客户端 IP 不在放行白名单中，交互模式支持一键加入 `EXTRA_ALLOW` 白名单或中止应用，非交互模式直接中止拦截。
- **60 秒失联自动回滚（Dead-Man Switch）**：当交互应用修改了覆盖当前 SSH 端口的规则时，自动启动 60 秒倒计时回滚保护；您需新开 SSH 窗口验证连通后输入 `ok` 确认，超时未确认则自动恢复旧规则或清空防火墙表，彻底杜绝失联锁机。

### 4. 零干扰已部署业务与 Docker 端口
- `table inet setip_geoip` 始终采用 `policy accept`，前三条规则为 `ct state established,related accept`、`iifname "lo" accept` 与 `fib daddr type != local accept`，**仅对访问本机的显式配置端口生效**，Docker 容器出站流量及未配置的 Web / 面板 / 容器端口完全不受影响。
- 端口转发 DNAT 规则强制限定 `fib daddr type local`（绝不劫持 Docker 容器主动访问外部同端口的出站连接），并采用 `ct mark & 0xffff0000 == 0x5e710000` 定向 `masquerade` 与 `DOCKER-USER` 专属 `connmark` 兼容规则，绝不使用全局泛匹配 masquerade，与 Docker 虚拟网络和平共存。
- 禁用开关或清空规则时**立即删除对应的 nftables 表及 `DOCKER-USER` 兼容规则**，绝不留僵死规则。

### 5. NPM 自动检测与短路径引用
- 自动识别 Docker / Podman 的 NPM 容器及其宿主机 `/data` 挂载目录（或原生 Nginx 目录），生成简洁易记的 `.conf` 文件（`china.conf`、`cn.conf`、`gx.conf`、`gx_hb_gd.conf`）。
- 在菜单 **3 -> 4** 添加 NPM 多省合并自定义组后，自动拉取最新 IP 库并立即生成对应 `.conf` 文件与重载 Nginx（无需返回主菜单选 6，且不触碰现有防火墙与端口转发规则）。
- 清理陈旧 `.conf` 前自动扫描 `proxy_host/*.conf`，仍在被引用的旧文件会保留并发出醒目警告，避免误删导致 Nginx 无法重载。
- 重载前自动执行 `nginx -t`，校验失败立即回滚至备份版本。

### 6. 旧版残留及时清理与完全卸载
- 自动检测并一键清理旧版 `geoip_region` / `geoip_all` nftables 表、旧 systemd 服务、`/root/geoip`、旧 crontab 与未被引用的 6 位数字 `.conf`。
- `setip uninstall` 可一键清空两张 nftables 表（`setip_geoip` 与 `setip_forward`）、systemd 服务、两条定时任务、`/opt/geoip` 与 `/usr/local/bin/setip`。

---

## 交互菜单与命令行子命令

直接运行 `setip` 进入 10 项中文主菜单：

1. **管理端口地区限制（防火墙）**：添加 / 修改 / 删除端口地区规则（支持空格或逗号分隔多端口，如 `55822,8096`，明确标注当前 SSH 端口，未配置端口零干扰）
2. **管理端口转发加速**：添加 / 修改 / 删除端口转发（TCP / UDP / TCP+UDP、域名目标、一键联动 GeoIP、手动触发 `pf-refresh`）
3. **管理 NPM 地区规则**：开关 NPM、自动检测安装目录、一键切换 443 策略（NPM 按站点 vs 防火墙全局）、添加 / 删除多省合并组（`3 -> 4` 添加自定义组后自动拉取 IP 库并立即生成应用与重载 Nginx，无需返回主菜单选 6）
4. **查看 NPM 引用清单**：直接列出可复制粘贴的 `include /data/geoip/xxx.conf;` 语句
5. **高级设置**：额外 IPv4 白名单 (`EXTRA_ALLOW`，支持空格或逗号分隔)、IPv6 策略 (`drop`/`ignore`)、内网放行 (`LOCAL_ALLOW`)、SSH 60 秒自动回滚开关、下载代理 (`PROXY`)、全 34 省生成开关、定时更新与域名转发 5 分钟刷新开关
6. **立即应用所有规则**：更新 IP 库并同步防火墙、端口转发与 NPM
7. **清理旧规则与历史残留**：清理 `geoip-region` / `geoip-all` / 孤立 `.conf`
8. **查看当前详细状态与日志**：查看规则汇总、两张 nftables 实时状态与最近日志
9. **更新 `setip` 到最新版本**：自动绕过缓存下载并原子替换脚本，更新后自动热重载新版脚本并即时刷新版本号（无需退出再进入）
10. **完全卸载 `setip`**

### 命令行快捷子命令

```bash
setip                  # 启动交互式管理菜单
setip apply            # 更新 IP 库并应用防火墙、端口转发与 NPM 规则
setip apply --force    # 跳过 SSH 防锁死拦截强制应用
setip update           # 同 apply（供 crontab 自动调用）
setip pf-refresh       # 仅刷新端口转发域名 DNS 解析（IP 变化时才重载）
setip status           # 查看当前规则、两张 nftables 表状态与最近日志
setip detect-npm       # 自动检测 NPM 容器与宿主机挂载路径
setip cleanup-legacy   # 一键清理旧版 geoip_region / geoip_all 残留
setip self-update      # 检查并更新 setip 到最新版本
setip uninstall --yes  # 无确认完全卸载 setip
setip --version        # 查看当前版本号
setip --help           # 查看帮助信息
```

---

## Emby 端口转发加速实战示例

假设您有一台线路更好的中转 VPS，希望通过中转机 `8096` 端口转发到远端 Emby 服务器 `emby.example.com:8096`，且仅允许 **广西 (`gx`)** 用户访问：

1. 运行 `setip`，选择 **2. 管理端口转发加速** -> **1. 添加端口转发规则**：
   - 本机监听端口：输入 `8096`（自动校验不与 SSH 及已有转发冲突）
   - 目标主机：输入 `emby.example.com`（支持 IPv4 或域名）
   - 目标端口：直接回车默认 `8096`
   - 转发协议：选 `1` (TCP)（如需游戏/QUIC 可选 `2` UDP 或 `3` TCP+UDP）
   - 规则备注：输入 `emby`
2. 紧接着脚本会询问 `是否同时限制转发端口 8096 的访问地区？ [y/N]`：
   - 输入 `y`，地区输入 `gx`（或 `20` / `广西`），自动联动添加 GeoIP 规则 `gx|8096`。
3. 返回主菜单选择 **6. 立即应用所有规则**：
   - 自动开启内核 `net.ipv4.ip_forward = 1`（写入独立 `/etc/sysctl.d/99-setip-forward.conf`，绝不覆盖系统其他 sysctl 配置）。
   - 加载 `table inet setip_geoip`（`-150` 过滤非广西来源）与 `table ip setip_forward`（`-110` `fib daddr type local` + `ct mark` DNAT 与 `110` 定向 masquerade），并在 Docker 主机自动同步 `DOCKER-USER` `connmark` 放行规则。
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

或在菜单中选择 **7. 清理旧规则与历史残留**。对于仍在被 NPM 站点引用的旧 6 位 `.conf` 文件（如 `450000.conf`），`setip` 会安全保留并提示您先在 NPM 面板修改为 `gx.conf`。

### 完全卸载

```bash
setip uninstall
```

（自动化场景可使用 `setip uninstall --yes`；非交互模式下未传入 `--yes` 会安全中止）。卸载将清空 `table inet setip_geoip` 与 `table ip setip_forward`（含 `DOCKER-USER` 中的 `setip-forward` 兼容规则）、移除 `/etc/sysctl.d/99-setip-forward.conf`、停止并删除 `setip-geoip.service`、移除全部 `setip` 定时任务、删除 `/opt/geoip` 与 `/usr/local/bin/setip`。NPM 数据目录中的 `.conf` 文件默认保留以防影响正在引用的反代站点，不再需要时可手动删除；若主机仍存在旧版 `geoip_region` / `geoip_all` nftables 表，卸载时会发出提醒（请通过 `setip cleanup-legacy` 清理）。

### 开发者源码构建

仓库采用模块化源码管理（`src/header.sh`、`src/fw_forward.sh`、`src/npm_ui.sh`、`src/engine.py`），通过以下命令打包为单文件 `setip.sh` 并运行本地自动化测试：

```bash
python3 scripts/build.py
python3 scripts/build.py --check
bash tests/test_setip.sh
```
