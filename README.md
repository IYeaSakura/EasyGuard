# SakuraGuard

> A lightweight, self-hosted WireGuard VPN toolkit for rapidly deploying your own node, with cross-platform clients, GitHub-only smart routing, automatic IP refresh, and built-in security auditing.

**GitHub 仓库描述（可直接复制）：**

```text
A lightweight self-hosted WireGuard VPN toolkit for one-command node deployment, cross-platform clients, GitHub-only smart routing with auto-refreshing IP ranges, and built-in security auditing.
```

---

## 项目定位

个人快速搭建 WireGuard VPN 节点。服务端一键完成 WireGuard、Web 管理台、HTTPS 证书与安全审计的部署；客户端提供 Linux 服务器接入脚本和 Win11 / Android / Ubuntu 的导入配置。默认只让 GitHub 相关流量走隧道，同时提供全局代理模式。

## 功能

- **WireGuard 服务端**：自动生成密钥、对等体、NAT 转发与防火墙规则
- **WebUI**：设备增删启停、设备改名、配置与二维码下载、连接状态看板、审计查询与导出
- **HTTPS**：通过 `vpn.<你的域名>` 自动申请 Let's Encrypt 证书，80 端口用于续期
- **GitHub 智能分流**：从 `api.github.com/meta` 同步 web / git / packages 官方 IPv4 段
  - 服务端每小时自动刷新并重新生成所有客户端配置与二维码
  - Linux 客户端每小时自动刷新本地路由
  - WebUI 提供“立即更新”按钮
- **全局代理**：Linux 客户端执行 `vpn-routes.sh global-on/off` 即可切换；自动豁免 SSH 管理 IP 与内网地址，避免断连
- **安全审计**：JSONL 审计报告连接状态、流量、管理员登录/失败、设备变更、配置下载与导出；`auditd` 监听配置目录变更；日志保留 90 天

## 目录结构

```text
SakuraGuard/
├── config.env.example          # 域名、公网 IP、端口等配置模板
├── server/
│   ├── setup_vpn.sh            # WireGuard 服务端基础部署
│   ├── setup_webui.sh          # WebUI + Nginx HTTPS + 证书
│   ├── vpnctl                  # WebUI 通过 sudo 调用的受控操作
│   ├── app.py                  # Flask WebUI
│   ├── vpn-audit-collect.sh    # 连接状态采集
│   ├── vpn-audit-report.sh     # 命令行审计报告
│   ├── vpn-github-ips.service  # GitHub IP 库刷新服务
│   ├── vpn-github-ips.timer    # 每小时刷新
│   ├── vpn-audit.*             # 审计采集定时器
│   ├── nginx-vpn-webui.conf    # Nginx HTTPS 反代
│   ├── vpn-webui.service       # WebUI systemd 服务
│   ├── logrotate-vpn-audit     # 审计日志轮转
│   ├── auditd-vpn.rules        # auditd 规则
│   └── reload-nginx.sh         # 证书续期钩子
├── client/
│   ├── setup_client.sh         # Linux 客户端一键接入
│   ├── vpn-routes.sh           # 分流/全局切换与路由刷新
│   ├── vpn-github-routes.service
│   ├── vpn-github-update.service
│   └── vpn-github-update.timer
├── examples/
│   └── client.conf.example     # 不含真实密钥的配置示例
└── README.md
```

## 快速开始

### 1. 准备域名与安全组

- 将 `vpn.example.com` 解析到服务器公网 IP
- 安全组放行：

| 端口 | 协议 | 用途 |
|---|---|---|
| 22 | TCP | SSH |
| 51820 | UDP | WireGuard |
| 443 | TCP | WebUI HTTPS |
| 80 | TCP | ACME 证书申请与续期 |

### 2. 配置变量

```bash
cp config.env.example config.env
vim config.env
```

至少修改 `VPN_DOMAIN`、`VPN_HOST`、`VPN_PORT`。

### 3. 部署服务端

在服务器上以 root 执行：

```bash
apt update && apt install -y wireguard qrencode auditd curl python3 jq
# 将本项目上传到服务器，例如 /opt/sakuraguard
cd /opt/sakuraguard
bash server/setup_vpn.sh
bash server/setup_webui.sh
```

`setup_webui.sh` 会输出一次随机生成的初始管理员密码，并写入 `/opt/vpn-webui/initial_password.txt`。登录后请立即在「修改密码」中更换。

打开 WebUI：`https://vpn.example.com`

### 4. 添加设备

在 WebUI「设备」页面填写设备名和使用人，点击“生成并添加”。每个设备都有独立密钥对。

- `GitHub 配置`：仅 GitHub 相关 IP 走隧道
- `全局配置`：所有流量走隧道
- `二维码`：Android 客户端直接扫码导入
- 设备表格中可直接修改设备名、启用/停用、吊销

### 5. 客户端导入

- **Windows 11**：安装 WireGuard 官方客户端 → 导入隧道 → 选择 `.conf` 文件
- **Android**：安装 WireGuard 客户端 → 扫 WebUI 二维码
- **Ubuntu**：安装 `wireguard-tools` → 将 `.conf` 放到 `/etc/wireguard/wg0.conf` → `systemctl enable --now wg-quick@wg0`

所有配置里的 Endpoint 都是 `vpn.example.com:51820`，不要在客户端写死服务器 IP。

### 6. Linux 服务器接入（可选）

把 WebUI 下载的全局配置保存为目标服务器的 `/root/peer.conf`，GitHub IP 种子保存到 `/root/github_ips.seed`，然后在目标服务器执行：

```bash
cd /opt/sakuraguard
bash client/setup_client.sh
```

脚本会建立 `wg0`、`Table=off` 策略路由、GitHub 分流、每小时路由刷新服务和独立的路由管理服务。

## GitHub IP 自动更新

- 服务端：`vpn-github-ips.timer` 每小时执行 `vpnctl refresh-ips`
  - 拉取 `https://api.github.com/meta`
  - 合并 web / git / packages 的 IPv4 段并去重
  - 重新生成所有设备的 `.conf` 与二维码
  - 写入审计事件 `github_ips_updated`
- 客户端：`vpn-github-update.timer` 每小时刷新本地 `ip route`
- WebUI 总览页显示当前 IP 段数量与最后更新时间，并提供“立即更新”按钮

## 全局代理模式

在 Linux 客户端上：

```bash
/usr/local/sbin/vpn-routes.sh global-on     # 开启全局代理
/usr/local/sbin/vpn-routes.sh global-off    # 回到 GitHub 分流
/usr/local/sbin/vpn-routes.sh status        # 查看模式、路由数与快照
```

全局模式会保留 SSH 管理地址和内网段的直连路由，避免远程连接中断。

## 安全审计

WebUI「安全审计」页支持按时间和事件类型筛选、导出 JSONL。记录的事件包括：

- `admin_login` / `admin_login_failed` / `admin_logout`
- `peer_created` / `peer_renamed` / `peer_revoked` / `peer_enabled` / `peer_disabled`
- `config_downloaded` / `qr_generated` / `audit_exported`
- `github_ips_updated` / `github_ips_refreshed`
- `peer_status`：每 5 分钟记录握手时间、收发流量、接入地址和在线状态

命令行查看最近 24 小时摘要：

```bash
/usr/local/sbin/vpn-audit-report.sh
```

## 安全建议

- 不要在仓库中提交真实客户端 `.conf`、二维码或 `config.env`
- WebUI 初始密码是随机生成的，登录后立即修改
- 如需公网访问 WebUI，建议把 443 的来源 IP 限制为你的常用地址
- 定期在 WebUI 吊销不再使用的设备
- 本项目用于个人合法的网络访问需求，请遵守所在地法律法规

## 许可证

个人项目，按需要自行使用与修改。
