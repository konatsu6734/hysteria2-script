# hysteria2-script

Hysteria 2 服务端一键部署脚本，适用于 **Alpine Linux（OpenRC）**，并附带一个 Realm 端口转发（中转）脚本。

## 快速开始

请在 **root** 用户下执行，系统需为 Alpine Linux。

### 1. 部署 Hysteria 2 服务端

```bash
wget https://raw.githubusercontent.com/konatsu6734/hysteria2-script/refs/heads/main/hy.sh && bash hy.sh
```

下载并运行 `hy.sh`。脚本会自动安装依赖、下载 Hysteria 2 二进制，按提示生成配置文件与 OpenRC 服务，最后输出 `hy2://` 订阅/分享链接（装有 `qrencode` 时还会显示二维码）。

### 2. 部署 Realm 端口转发（可选，用于中转）

```bash
wget https://raw.githubusercontent.com/konatsu6734/hysteria2-script/refs/heads/main/realm.sh && bash realm.sh
```

下载并运行 `realm.sh`。脚本会安装 Realm 二进制并交互式询问中转模式、监听端口、落地机地址等，生成 `/etc/realm/config.toml` 与 OpenRC 服务，启动后即可把本机端口转发到落地机的 Hysteria 2 端口。

## 脚本说明

### hy.sh — Hysteria 2 一键部署

- 自动安装依赖（`bash wget curl openssl openrc lsof coreutils ca-certificates`）
- 自动下载 Hysteria 2 最新版（支持 `x86_64` / `aarch64` / `armv7l`）
- 生成 `/etc/hysteria/config.yaml` 和 `/etc/init.d/hysteria`
- 提供两种配置方式：
  - **1. 全自动默认配置（默认）**：SNI `www.bing.com`、端口 `34567`、随机密码、伪装站点 `https://www.bing.com`、自签证书（含 `pinSHA256`）、IPv4
  - **2. 自定义配置**：可选择端口、密码、伪装 URL、IPv4/IPv6，以及 TLS 方式（自签证书或 ACME HTTP-01）
- ACME HTTP-01 需要域名解析到本机，并放行 TCP 80 端口
- 若已存在 `/etc/hysteria/config.yaml`，会询问是否覆盖

相关文件：

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/hysteria` | Hysteria 2 二进制 |
| `/etc/hysteria/config.yaml` | 服务端配置 |
| `/etc/init.d/hysteria` | OpenRC 服务脚本 |
| `/var/log/hysteria.log` | 运行日志 |
| `/var/log/hysteria.error.log` | 错误日志 |

常用命令：

```bash
service hysteria start     # 启动
service hysteria stop      # 停止
service hysteria restart   # 重启
service hysteria status    # 查看状态
cat /etc/hysteria/config.yaml        # 查看配置
tail -f /var/log/hysteria.log        # 查看实时日志
tail -f /var/log/hysteria.error.log  # 查看实时错误日志
```

> 脚本结束时会打印一键卸载命令，直接复制执行即可。

### realm.sh — Realm 端口转发

- 仅支持 Alpine Linux（musl），自动安装 `curl ca-certificates openrc tar`
- 从 `zhoner/realm` 的 Releases 下载对应架构的 Realm 二进制，安装到 `/usr/local/bin/realm`
- 交互式配置：
  - 转发模式：**仅 UDP**（推荐，Hysteria 2 / QUIC 使用）或 **UDP + TCP**
  - 本机 Realm 监听端口（默认示例 `33377`）
  - 落地服务器 IP 或域名、落地端口（例如 Hysteria 2 的监听端口）
- 生成 `/etc/realm/config.toml` 与 `/etc/init.d/realm`
- 若已有配置，会先备份到 `/etc/realm/backup-<日期时间>/`

相关文件：

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/realm` | Realm 二进制 |
| `/etc/realm/config.toml` | 转发配置 |
| `/etc/init.d/realm` | OpenRC 服务脚本 |
| `/var/log/realm.log` | 运行日志 |
| `/var/log/realm.err` | 错误日志 |

常用命令：

```bash
rc-service realm start     # 启动
rc-service realm stop      # 停止
rc-service realm restart   # 重启
rc-service realm status    # 查看状态
tail -f /var/log/realm.log   # 查看实时日志
tail -f /var/log/realm.err   # 查看实时错误日志
```

与 Hysteria 2 配合使用时：客户端连接 **中转机 IP:Realm 监听端口**，Realm 把流量转发到 **落地机 Hysteria 2 端口**。客户端中的 SNI、密码、`insecure`、`pinSHA256` 等参数保持落地机 Hysteria 2 的配置不变。

## 注意事项

- 两个脚本都需要 **root** 权限，且仅支持 **Alpine Linux**。
- 记得放行防火墙/安全组端口：
  - Hysteria 2：UDP 监听端口（默认 `34567`）；使用 ACME HTTP-01 时还需 TCP 80
  - Realm：本机监听端口的 UDP（选择 UDP + TCP 时再加 TCP）；出站到落地端口的 UDP（及 TCP）
- 配置文件中包含连接密码，请勿公开泄露。
- Realm 的二进制与 Hysteria 2 的二进制均从外网下载，网络受限时可能失败。

## 卸载

Hysteria 2（`hy.sh` 结束时会打印完整卸载命令）：

```bash
service hysteria stop
rc-update del hysteria
rm -f /etc/init.d/hysteria /usr/local/bin/hysteria
rm -rf /etc/hysteria
```

Realm：

```bash
rc-service realm stop
rc-update del realm
rm -f /etc/init.d/realm /usr/local/bin/realm
rm -rf /etc/realm
```
