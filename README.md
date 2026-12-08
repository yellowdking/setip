# setip — Linux GeoIP 地区访问限制与端口转发工具

`setip` 是 Linux 端口地区访问限制、端口转发与 Nginx / NPM 规则管理工具，支持中国 34 省、`china`（中国大陆）、`cn`（中国含港澳台）及自定义多省合并组。

---

## 一键安装并运行

```bash
(curl -fsSL https://raw.githubusercontent.com/yellowdking/setip/main/setip.sh -o /usr/local/bin/setip || wget -qO /usr/local/bin/setip https://raw.githubusercontent.com/yellowdking/setip/main/setip.sh) && chmod +x /usr/local/bin/setip && setip
```

安装完成后运行 `setip` 打开交互菜单，或使用命令行子命令。

---

## 核心功能

1. **中国 34 省简码与多省合并**
   - 支持序号（`20,17,19`）、2 位简码（`gx,hb,gd`）、省名（`广西,湖北,广东`）、6 位代码（`450000`）与 `china` / `cn`，可组合为合并组（如 `gx_hb_gd`）。

2. **端口限制（防火墙）**
   - 支持单端口与端口范围（如 `50000-50010`）、单条规则启停（`on` / `off`）、IPv4/IPv6 白名单、内网放行、IPv6 策略切换与 SSH 端口 60 秒自动回滚保护。

3. **端口转发**
   - 支持 TCP / UDP / TCP+UDP（同端口分协议共存）、单端口与范围映射（含 `same` 1:1 映射）、单条规则启停。
   - 支持域名 DNS 试解析、定时自动刷新与联动地区限制，兼容 Docker / Podman / ufw / firewalld。

4. **NPM / 反代地区规则**
   - 自动识别 Docker / Podman NPM、NPMplus、1Panel OpenResty 与原生 Nginx，生成 `.conf` 规则并校验重载，支持生成 `cloudflare-realip.conf`。

5. **应急暂停、健康体检与离线测试**
   - `setip pause` / `setip resume` 支持按模块暂停与恢复（可选定时自动恢复）。
   - `setip doctor` 检查内核转发、定时任务、连接跟踪、缓存与转发连通性。
   - `setip test <IP> [端口]` 离线测试 IP 归属省份与放行判定。

6. **本地缓存与模块化应用**
   - 防火墙、端口转发与 NPM 可独立应用，日常变更优先复用本地缓存。

---

## 交互菜单与命令行用法

### 6 项中文主菜单

运行 `setip` 进入主菜单：

1. **端口限制**：添加 / 修改 / 批量删除 / 启停单条规则、防火墙开关与策略设置
2. **端口转发**：添加 / 修改 / 批量删除 / 启停单条规则、范围映射、联动地区限制、DNS 刷新与自动刷新开关
3. **NPM 规则**：开关 NPM、环境检测与目录设置、443 策略、自定义组管理与启停、引用清单、全 34 省开关、Cloudflare 真实 IP
4. **状态与测试**：查看状态、离线 IP 测试、查看日志、健康体检
5. **应用与更新**：复用本地缓存应用，或联网更新 IP 库并全量应用
6. **系统设置**：IPv4/IPv6 白名单、下载代理、定时更新、清理旧版残留、更新脚本（回退见命令行 `self-update --rollback`）、完全卸载、应急暂停/恢复

主菜单快捷操作：`p` 暂停/恢复、`c` 清理残留（存在旧版残留时显示）、`r` 还原配置（存在未确认回滚时显示）。

### 命令行子命令

```bash
setip                                    # 打开交互菜单
setip status [-v|--verbose] [--json]     # 查看状态、规则计数与转发解析 IP
setip test <IP> [端口]                   # 离线测试 IP 归属省份与放行判定
setip doctor [--json]                    # 系统与转发链路健康体检

# 防火墙规则管理
setip fw list [--json]
setip fw add <端口/范围> <地区> [--replace] [--apply] [--force] [--json]
setip fw del <端口/范围|序号> [--apply] [--json]
setip fw toggle [端口/范围|序号] [on|off] [--apply] [--force] [--json]

# 端口转发管理
setip pf list [--json]
setip pf add <本机端口/范围> <目标主机> [目标端口|same] [--tport 目标端口] [--proto tcp|udp|both] [--label 备注] [--geoip 地区|--with-geoip [地区]] [--no-probe] [--apply] [--force] [--json]
setip pf del <端口/范围[/proto]|序号> [--proto tcp|udp|both] [--apply] [--json]
setip pf toggle [端口/范围[/proto]|序号] [on|off] [--proto tcp|udp|both] [--apply] [--force] [--json]

# NPM 规则管理
setip npm list [--json]
setip npm add <地区> [组名] [--replace] [--no-enable] [--apply] [--force] [--json]
setip npm del <组名|序号> [--clean-includes] [--apply] [--json]
setip npm toggle [组名|序号] [on|off] [--clean-includes] [--apply] [--json]
setip npm cf-realip [on|off|toggle] [--clean-includes] [--apply] [--json]
setip npm clean-includes [组名|文件名.conf|--all] [--apply] [--json]
setip npm-list                           # 打印 NPM 引用清单
setip detect-npm                         # 自动检测 NPM 环境与挂载目录

# 应用、暂停与维护
setip apply [--cache] [--fw] [--pf] [--npm] [--refresh] [--force]
setip pause [fw|pf|all] [--minutes 15]   # 应急暂停（不传 --minutes 则需手动恢复）
setip resume [fw|pf|all] [--if-expired]  # 恢复已暂停模块
setip pf-refresh                         # 刷新域名转发 DNS 解析
setip update [--fw] [--pf] [--npm] [--cache] [--force]  # 更新 IP 库并应用规则
setip cleanup-legacy                     # 清理旧版残留
setip self-update [--rollback] [--allow-downgrade] [--skip-verify]
setip uninstall [--yes] [--purge-npm] [--clean-includes] [--force]  # 完全卸载
setip --version
setip --help
```

---

## 端口转发与地区联动示例

通过命令行将本机 `50000-50010`（TCP/UDP）转发到 `emby.example.com` 同端口，并仅允许广西与广东访问：

```bash
setip pf add 50000-50010 emby.example.com same --proto both --label emby --geoip gx,gd --apply
```

或使用单端口：

```bash
setip pf add 8096 emby.example.com 8096 --proto tcp --label emby --geoip gx --apply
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

在 NPM 后台 **Proxy Hosts** -> **Advanced** -> **Custom Nginx Configuration** 中引入对应规则文件：

```nginx
# 仅允许中国大陆访问
include /data/geoip/china.conf;

# 仅允许中国（含港澳台）访问
include /data/geoip/cn.conf;

# 仅允许广西单省访问
include /data/geoip/gx.conf;

# 允许自定义多省合并组
include /data/geoip/gx_hb_gd.conf;
```

若站点经由 Cloudflare 代理，可开启真实 IP 还原并在站点中引入 `cloudflare-realip.conf`（建议限制源站 443 仅允许 Cloudflare 回源）：

```bash
setip npm cf-realip on --apply
```

```nginx
include /data/geoip/cloudflare-realip.conf;
include /data/geoip/china.conf;
```

---

## 旧版迁移、卸载与源码构建

### 清理旧版残留

```bash
setip cleanup-legacy
```

### 完全卸载

```bash
setip uninstall
```

非交互场景可使用 `setip uninstall --yes`。

### 源码构建与测试

```bash
python3 scripts/build.py
python3 scripts/build.py --check
python3 -m unittest discover -s tests -p "test_*.py" -v
bash tests/test_setip.sh
```
