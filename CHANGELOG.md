# Changelog

## v3.0.0

- 使用 Go 1.24 单静态二进制完全重写（零第三方依赖），提供 `linux/amd64` 与 `linux/arm64` 发行包及薄安装脚本 `install.sh`。
- 配置迁移为强类型 TOML（`/opt/geoip/config.toml`），内置严格字段与语义校验及精确行号/键名报错，并提供 `setip migrate` 一键无执行迁移旧版 `geoip.conf`。
- 完整保留并统一加固全部核心能力：
  - `nftables` 防火墙按地区限流与端口转发（原子快照、失败自动回滚、SSH 确认保护、RFC 6761 `.invalid` 拦截、准确增量 compat 回滚）。
  - 每日自动更新的 GeoIP 数据集内置 Ed25519 验签、全量 SHA-256、防回滚、防骤降/骤增及省份互斥校验。
  - NPM / Native Nginx 词法级 `include` 清理、面板自适应二进制识别与部署回滚。
  - 统一 `--json` 输出契约与极简 6 项交互主菜单。

## v2.5.7

- 最后一个 Bash 版本系列。
