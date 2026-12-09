# Changelog

本项目遵循语义化版本。日期为 UTC。

## v2.5.7 — 2026-12-09

封堵防火墙全路径回滚 fail-open、补齐客户端防骤降护栏与生产/客户端阈值对齐。

### 修复

- **防火墙全路径回滚不再 fail-open**：`apply_nft_with_rollback` 在表原本存在时优先通过 `nft list table inet setip_geoip` 导出实时内核快照；所有回滚分支（持久化失败、信号中断、看门狗超时、未确认回滚）在 `table_existed_before=1` 且无有效快照时绝不调用 `clear_firewall_table` 清空防护表。
- **客户端补齐 anti-shrink 防骤降护栏**：`engine.py` 在 `validate_dataset` 中新增相对本地缓存的 IP 总量骤降拦截（全国 -30%、单省 -50%，支持 `SETIP_ALLOW_SHRINK=1` 显式放行），防止截断重签导致端口大面积拒连或 SSH 锁死。
- **生产端 `sync_ip_data.py` 与客户端阈值完全对齐 + 密钥轮换检测**：`validate_dataset` 强制校验客户端体积（1 MiB）、行数（全国 25k / 单省 20k / 全集 160k）与最小前缀 `/8` 上限；密钥轮换时自动验签旧 `.sig`，验签不通过即标记 `changed=true` 发布新签名。
- **`compat` 前置探测补全 `firewalld`**：`_apply_pf_nft_payload` 前置检查同步查询 `firewall-cmd --direct --query-rule`（含 `--permanent`），避免纯 firewalld 环境下回滚误删既有的 `setip-forward` direct 规则。
- **`load_config_readonly` 保留出错键名定位**：不再用通用文案覆盖 `_source_conf_file_safe` 写入的具体出错配置项名称。
- **`nft` 缺失时 `clear_*_table` 诚实报错并保留离线文件**、**`apply_fw_only` 空规则不推进 `APPLIED_DATA_TS`**、**`deploy_npm_confs` 拒绝非预期空目录清空规则**、**`_find_native_nginx_bin` 按面板目录优先匹配对应实例**。

## v2.5.6 — 2026-12-09

修复 v2.5.5 的 6 项回归与细节问题。

### 修复

- **`pf add --geoip` 同地区幂等修复**：修正误写函数名 `_regions_equal` → `_codes_equal`，同地区重复执行 `pf add --geoip` 不再必失败。
- **`pf add` 未传 `--label` 不覆盖已有自定义备注**：记录 `label_explicit` 区分显式传入与自动默认备注，幂等命中且未传 `--label` 时保留原备注并如实返回 JSON。
- **配置加载补齐 `EXTRA_ALLOW`/`CRON_SCHEDULE` 语义校验与出错键名定位**：`_source_conf_file_safe` 在加载期即校验 `EXTRA_ALLOW` 与 `CRON_SCHEDULE`，并在 `CONFIG_LOAD_ERR` 中明确指出非法键名与值；`escape_conf_val` 自动清理非制表符控制字符消除 `save_config` 自锁尾巴。
- **PF 回滚精准按前置状态还原 `sysctl`/`compat`**：改为分别记录前置 `SYSCTL_PF_FILE`、`ip_forward` 与 `iptables` 兼容规则存在状态，即便内核转发表原本已存在但本次新开了 `ip_forward`/compat，失败回滚同样精确还原。
- **`APPLIED_DATA_TS` 仅在实际加载规则后推进**：`apply_all` 中当 `ENABLE_FW="no"` 仅清空防火墙表时不再提前推进 `APPLIED_DATA_TS`，留待 NPM 实际重载成功后才落盘。
- **回归测试稳定化**：`tests/test_regressions.sh` 显式设置 `umask 022` 消除宿主 umask 干扰。

## v2.5.5 — 2026-12-09

一次性修复 v2.5.4 审计发现的 8 项边界与一致性问题。

### 修复

- **`APPLIED_DATA_TS` 仅在实际生效时推进且不跨操作残留**：`_apply_all_locked_impl` 仅在 NPM 开启并实际重载成功时才写入 `PENDING_DATA_TS`，FW 被 pause/unconfirmed 跳过且 NPM 关闭时不再误推进基线；`apply_*` 入口与出口统一清零 `PENDING_DATA_TS`。
- **PF 回滚覆盖 `sysctl`/`compat` 副作用并优先备份实时内核表**：`_apply_pf_nft_payload` 优先通过 `nft list table ip setip_forward` 导出实时内核表快照（内核表在但磁盘 `$PF_NFT` 缺失时不再误删生效表）；`sync_systemd` 等后置步骤失败时同步回滚 `sync_pf_forward_compat 0` 与 `sync_forward_sysctl 0`（并恢复 `ip_forward=0`）。
- **原子写拒绝目录目标**：`_atomic_install_file` 显式拒绝目录目标并改用 `mv -Tf`，防止将临时文件移入目录造成假成功。
- **配置加载补齐标量语义校验与转义往返修复**：`_source_conf_file_safe` 严格校验 `yes/no` 开关、`NPM_RUNTIME`、`IPV6_MODE` 与 `SSH_ROLLBACK_TIMEOUT` 值域，拒绝 `ENABLE_FW="maybe"` 等拼写错误静默关防火墙；`escape_conf_val` 与 `_parse_quoted_conf_token` 支持 `\t` 与转义后的 `\$(` / `` \` `` 安全往返（消除代理密码含特殊字符时 `save_config` 自锁），同时继续拒绝手工注入的未转义 `$(` / 反引号。
- **NPM 回滚防符号链接、`reload_rc=4` 自动回滚与无效清理目标报错**：`_restore_npm_backup` 与 `deploy_npm_confs` 改用 `mktemp` 随机临时名、禁止符号链接/目录目标并使用 `cp -P -p` + `mv -Tf`；`deploy_npm_confs` 在 `reload_rc=4`（容器/Nginx 中途异常）时同样触发回滚；`clean_npm_geoip_includes` 收到非法目标名返回非零不再假成功。
- **`pf add` 幂等命中诚实更新/校验与 `self-update --rollback` 路径保护**：`pf add` 命中已有规则时更新新 `label`（JSON 如实返回存储值）并在 `--geoip` 与已有防火墙地区冲突时显式报错；`self-update --rollback` 补齐 `validate_safe_path`、`_destructive_target_reason` 与符号链接/目录保护。

## v2.5.4 — 2026-12-09

修复 v2.5.3 中防回滚基线主路径与端口转发备份/回滚的 5 项回归与隐患。

### 修复

- **防回滚基线真正生效且防环境变量注入**：`header.sh` 启动时显式初始化 `APPLIED_DATA_TS=""` 与 `PENDING_DATA_TS=""`（防止 `APPLIED_DATA_TS=...` 环境变量注入拉低/拉高基线）；`sync_ip_lists` 在任何校验前调用 `read_applied_state` 从 `.applied_state` 加载真实基线；新时间戳暂存至 `PENDING_DATA_TS`，仅在防火墙/NPM 规则实际应用成功后随 `write_applied_state_field` 原子持久化（移除 `|| true` 吞错，应用失败不再提前推进基线）。
- **防回滚基线缺失或损坏均 fail-closed**：`PREV_MANIFEST_TS` 格式非法时直接拒绝，不再静默跳过；严格模式下本地缓存已有旧名单/签名却缺少 `manifest.json` 时直接拒绝，杜绝“删除缓存 `manifest.json` 绕过基线”。
- **镜像探活彻底摘除防回滚时间戳**：`_validate_ip_dataset_dir` 改为显式读取 `_VALIDATE_PREV_MANIFEST_TS`，`_probe_base_url_mirror` 探活时置空 `_VALIDATE_PREV_MANIFEST_TS=""`，确保滞后镜像探活不被误拒，与真实拉取的严格防回滚不再冲突。
- **端口转发备份失败立即中止且回滚原子化**：`_apply_pf_nft_payload` 在备份现有 `$PF_NFT`/`$PF_DNS_STATE` 失败时直接报错返回，不再误判为“文件原本不存在”导致回滚 `rm -f` 删掉完好原文件；规则与 DNS 状态写入及回滚还原均改为同目录临时文件 + `mv -f` 原子替换，回滚失败显式输出错误日志。

## v2.5.3 — 2026-12-09

修复 v2.5.2 引入的回归，并补上最后一条未修 P1。

### 修复（v2.5.2 引入的副作用）

- **取锁不再改动已存在的状态目录权限**：只收紧本次创建的目录，预置的 0755 目录不会再被 `pf add` 之类操作悄悄改成 0700。
- **镜像探活不再传入缓存基线**：镜像快照滞后于本地缓存时不再被判失败，恢复「主源不可用时切换镜像」的能力。
- **防回滚基线改用已验签的时间戳**：基线取自 `.applied_state` 中持久化的 `APPLIED_DATA_TS`（上次通过验签并应用的时间），不再读取磁盘上未验签的旧 manifest，删除旧 `.sig` 无法再让重放检查失效。首次升级尚无该字段时，仍会校验缓存 manifest 的签名，签名无效直接拒绝并给出清理提示。
- **空的未确认标记自动清理**：空/截断的 `.fw_unconfirmed` 不再让非交互 apply 永久跳过防火墙；非空标记仍照常阻断。
- **破坏性路径判定加固**：先折叠重复斜杠与尾斜杠并做 `realpath` 解析，`//etc/nginx`、`/etc/nginx//conf.d` 以及指向系统目录的符号链接均被拦截；补充 `/var/www`。`/data` 等业务目录仍允许。
- **构建期函数重名检查**：覆盖同行函数体 `foo() { ...; }`。

### 修复（此前遗留的 P1）

- **端口转发回滚同时还原内核与落盘文件**：`_apply_pf_nft_payload` 在失败回滚时，除内核表外还会把 `$PF_NFT` 与 `$PF_DNS_STATE` 还原为应用前的版本；此前只回滚内核，重启会加载被否决的规则，`pf-refresh` 也会因基线被改写而不再自愈。
  - 更正：v2.5.2 的 CHANGELOG 曾误称此项已在 v2.5.1 修复，实际本版才修复。

### 验证

- Debian 12：`tests/test_setip.sh`（`SETIP_REAL_NFT_CHECK=1`）534 通过 / 0 失败；`tests/test_regressions.sh` 64 通过 / 0 失败；Python 单测 33 passed。
- shellcheck 0.9.0（CI 同版本）-S warning：0 条。

### 已知未修（留待后续）

- 混合代际缓存（新 manifest + 旧省份文件）、`apply --fw` 与 `apply_all` 提交顺序不对称、限时暂停不抗重启、共享锁 fail-open、引用扫描 fail-open、CF 残留清理、`require_root` 破坏 `--json` 契约。
- 测试套件仍全局 `SETIP_ALLOW_UNSIGNED_DATA=1`，严格模式下的探活只有函数级测试，缺少 CLI 端到端覆盖。

## v2.5.2 — 2026-12-09

以「失败路径不 fail-open、安全开关不静默失效」为主轴的审计修复批次。所有改动均带回归测试，
并在 Debian 12 上以 `SETIP_REAL_NFT_CHECK=1 SETIP_REAL_NGINX_CHECK=1` 跑完整套件验证。

### 修复（高危 / fail-open）

- **防火墙回滚不再误删生效表**：`_rollback_nft_before_watchdog` 仅在「内核原本无表」时清表；`clear_firewall_table` 在 nft 删除失败时不再删除离线规则文件，避免制造「内核有表、磁盘无备份」状态后把地区限制整个清空。
- **未确认回滚标记改为存在即阻断**：非交互模式下不再因配置 hash 变化而解除；`--force` 仍可越过。回滚后修改规则不再导致定时任务在无看门狗的情况下重载并覆盖开机持久化文件。
- **端口转发半回滚**：`$PF_NFT` / `$PF_DNS_STATE` 的写入顺序与回滚范围仍存在问题，v2.5.3 修复（见上）。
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
