# Changelog

## v3.3.1

- 使用 Go 生态主流标准库 `github.com/BurntSushi/toml`（零传递依赖）替换手写 TOML 子集解析器与序列化器，完整支持 TOML v1.0.0 规范（多行数组、单引号字面量、行内注释、点分键名等），同时保持严格未知键拒绝、默认规则值回填及原有扁平输出格式兼容。
- 将 `internal/config/config.go` 按职责拆分为 `config.go`（模型与 TOML 读写）与 `validate.go`（边界校验），减少约 450 行手搓解析代码。

## v3.3.0

- 新增全链路下载加速支持（`general.mirror` / `setip mirror set|clear`），兼容自建 HubProxy 等 GitHub 加速代理：
  - `install.sh` 支持 `--mirror` 参数并自动识别 HubProxy 改写前缀，装完自动持久化到 `config.toml`。
  - GeoIP 数据同步配置加速后自动通过官方 GitHub Raw 源（`raw.githubusercontent.com/metowolf/iplist/master/data`）拉取，失败自动回退直连与本地缓存。
  - `setip upgrade` 支持经加速代理通过 GitHub Releases API 查询版本并校验下载。
- 彻底清理已废弃的 v2 Bash/Python 遗留代码（`setip.sh`、`src/`、`scripts/build.py` 及旧测试）与 CI Python 步骤。
- 将 `internal/cli/cli.go` 按领域拆分为 `cmd_apply.go`、`cmd_fw.go`、`cmd_pf.go`、`cmd_npm.go`、`cmd_status.go`、`cmd_system.go`，提升可维护性。

## v3.0.0

- 使用 Go 1.24 单静态二进制完全重写（零第三方依赖），提供 `linux/amd64` 与 `linux/arm64` 发行包及薄安装脚本 `install.sh`。
- 配置迁移为强类型 TOML（`/opt/geoip/config.toml`），内置严格字段与语义校验及精确行号/键名报错，并提供 `setip migrate` 一键无执行迁移旧版 `geoip.conf`。
- 完整保留并统一加固全部核心能力：
  - `nftables` 防火墙按地区限流与端口转发（原子快照、失败自动回滚、SSH 确认保护、RFC 6761 `.invalid` 拦截、准确增量 compat 回滚）。
  - GeoIP 数据集内置全量 SHA-256、bogon/canary 检验、防骤降/骤增及省份互斥校验。
  - NPM / Native Nginx 词法级 `include` 清理、面板自适应二进制识别与部署回滚。
  - 统一 `--json` 输出契约与极简 6 项交互主菜单。

## v2.5.7

- 最后一个 Bash 版本系列。
