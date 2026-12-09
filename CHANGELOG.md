# Changelog

本项目遵循语义化版本。日期为 UTC。

## v2.5.2 — 2026-12-09

以「失败路径不 fail-open、安全开关不静默失效」为主轴的审计修复批次。所有改动均带回归测试，
并在 Debian 12 上以 `SETIP_REAL_NFT_CHECK=1 SETIP_REAL_NGINX_CHECK=1` 跑完整套件验证。

### 修复（高危 / fail-open）

- **防火墙回滚不再误删生效表**：`_rollback_nft_before_watchdog` 仅在「内核原本无表」时清表；`clear_firewall_table` 在 nft 删除失败时不再删除离线规则文件，避免制造「内核有表、磁盘无备份」状态后把地区限制整个清空。
- **未确认回滚标记改为存在即阻断**：非交互模式下不再因配置 hash 变化而解除；`--force` 仍可越过。回滚后修改规则不再导致定时任务在无看门狗的情况下重载并覆盖开机持久化文件。
- **端口转发半回滚**：`$PF_NFT` / `$PF_DNS_STATE` 的写入顺序与回滚范围问题在 v2.5.1 已修，本版补充了「探活阶段同样带基线」的一致性。
- **NPM 回滚先拷后删**：`_restore_npm_backup` 改为先落备份、再删除备份外的受管文件；拷贝失败/被中断不再留下悬空 include（否则下次 Nginx 重启全站不可用）。
- **NPM 目录映射不一致按失败处理**：容器内探针找不到 include 文件时返回 5 并回滚，不再只 warning 后打印「已重载成功」。
- **Nginx 引用扫描支持跨行 include**：`include` 与路径分行书写（合法配置）不再漏扫，避免误删仍在使用的 `.conf`。
- **镜像探活恒失败**：探活补齐 `manifest.json` + `.sig` 下载与验签；严格模式下主源不可用时可正常切换到签名镜像，而不再永远回退。
- **备注名自锁**：`--label` 的值会写入 `geoip.conf`，含 `$(` 或反引号会导致此后所有命令拒绝加载配置。现在备注名拒绝 Shell 元字符，并新增 `--label=值` 写法；`--label --json` 的字面量契约保持不变（误用已知选项时输出提示）。

### 修复（安全与健壮性）

- **验签开关收敛**：`SETIP_REQUIRE_DATA_SIG=0` 环境变量不再能单独关闭验签（会告警并忽略）；关闭验签只保留 `--allow-unsigned` / `SETIP_ALLOW_UNSIGNED_DATA=1` 单一入口。
- **Ed25519 拒绝小阶点**：拒绝 identity 等小阶公钥与小阶 R，堵住「identity 公钥对任意消息伪造有效签名」的理论路径（此前仅靠公钥硬编码兜底）。
- **防回滚基线先验签**：本地缓存 `manifest.json` 参与时间戳比较前先验签，签名无效则跳过基线并告警，不再让可写缓存者伪造未来时间戳阻断合法更新。
- **过期 manifest 可显式放行**：新增 `apply/update --allow-stale-manifest`；上游停更超过 90 天时不再只能回退旧缓存。
- **破坏性路径保护**：`self-update` 覆盖前校验 `SETIP_BIN_PATH`；`uninstall` 删除目录/二进制前叠加受保护路径校验（拒绝 `/etc/*`、`/usr/lib*`、`/var/lib/*`、`/root/*` 等，保留 `/root/geoip` 旧版例外）。
- **systemd 单元原子写**：unit 与 docker dropin 改为「临时文件 + rename」；`systemctl enable` 失败不再静默（systemd 未运行时降级为告警，避免容器内误报）。
- **日志截断保留 inode 与权限**：改为回写原文件，不再用 `mv` 换 inode，避免并发 `>>` 写入丢内容、以及 0644 被改成 0600。
- **锁目录权限**：取锁路径创建状态目录时收紧到 0700（此前 `load_config` 的 chmod 因目录已存在而永不执行）。
- **mkdir 兜底锁**：pid 文件写入失败时回滚锁目录；pid 缺失且超过 60 秒视为陈旧锁，不再永久死锁。
- **doctor 内核表检查**：表是否存在独立判定，「表被外部清空」不再被降级成「待应用」而漏报 error。
- **幂等判定**：`fw add` 的地区码比较忽略顺序与重复（`gd,hb` 与 `hb,gd` 视为同一规则）。
- **构建期函数重名检查**：覆盖 `function name()`、`function name`、缩进、`{` 换行等写法，避免重复定义被静默覆盖。
- **行数上限一致**：`generate` 路径补充 `SETIP_MAX_IPLIST_BYTES/LINES`，与 `validate` 对齐，修复 20001–25000 行省份数据「下载通过、生成永久失败」。

### 工程

- 新增 `.gitattributes`（强制 LF），修复 Windows 默认检出后 `build.py --check` 直接失败。
- 新增 `tests/test_regressions.sh`（55 项，免网络、免 nft/nginx 的失败路径回归），并接入 CI。
- README 补充回归套件运行方式。

## v2.5.1 — 2026-12-09

- 数据信任链 fail-closed：Ed25519 签名 manifest、逐文件 SHA-256、防回滚、防暴增。
- 配置解析器去 eval/source；锁定内置公钥，禁止环境变量替换。
- 缓存整集原子切换（symlink rename）。

## v2.5.0 — 2026-12-08

- 签名 manifest 与完整性校验、整数区间引擎、缓存原子切换、审计加固。

## v2.4.0 及更早

见 GitHub Releases。
