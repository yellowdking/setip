# setip

Linux 按地区限制端口访问、端口转发与 Nginx / NPM 地区白名单工具。

## 安装

直连安装：

```bash
curl -fsSL https://raw.githubusercontent.com/yellowdking/setip/main/install.sh | sudo bash
```

通过自建 [HubProxy](https://github.com/sky22333/hubproxy) 等 GitHub 加速代理安装（自动保存加速地址，后续 GeoIP 更新与程序升级全程走加速）：

```bash
curl -fsSL https://your-hubproxy.example.com/https://raw.githubusercontent.com/yellowdking/setip/main/install.sh | sudo bash
```

支持 `linux/amd64` 与 `linux/arm64`，安装至 `/usr/local/bin/setip`。

## 快速使用

```bash
# 交互菜单
setip

# 查看状态
setip status

# 设置 / 清除下载加速地址
setip mirror set https://your-hubproxy.example.com
setip mirror clear

# 添加防火墙地区规则并应用
setip fw add gx,gd 443,8443
setip apply

# 添加端口转发并应用
setip pf add 40588 192.168.5.14 same --proto both --label nas
setip apply --pf

# NPM 地区规则组
setip npm add gx_gd gx,gd
setip npm toggle gx_gd
setip apply --npm

# 测试 IP 命中情况
setip test 8.8.8.8 443

# 从旧版 geoip.conf 迁移至 config.toml
setip migrate
```

所有查询与变更命令均支持 `--json` 输出。

## 配置文件

默认路径：`/opt/geoip/config.toml`（从 v2 升级可运行 `setip migrate` 自动转换）。

## 许可

[MIT License](LICENSE)
