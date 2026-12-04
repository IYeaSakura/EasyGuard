# EasyGuard

**可以一个下午搭完的自建 WireGuard 节点 —— 服务端脚本、Web 控制台、三端客户端配置、GitHub 智能分流，以及一份看得懂的审计流水。**

[English](README.md) · [功能](#功能) · [快速开始](#快速开始) · [常见问题](#常见问题)

---

> ### 分不清 CIDR 和 CDN？
>
> 没关系。把这个仓库 clone 下来，丢给桌上的任意一个 Agent（WorkBuddy、Claude Code、Codex 都行），然后说一句：
>
> **「帮我部署一下。」**
>
> Agent 会自己读这份 README、填好 `config.env`、SSH 上去跑两个安装脚本、把客户端配置拉回你电脑，再告诉你点哪儿。你只需要出个域名，耐心由 Agent 出。
>
> 下面这份文档是写给坚持手搓的人的，也是写给 Agent 的 —— 让它知道什么叫「做完了」。

---

## 功能

| | |
|---|---|
| **服务端一键部署** | `server/setup_vpn.sh` 自动安装 WireGuard、生成密钥与对等体、配置 NAT 与防火墙，并设置 `wg-quick@wg0` 开机自启。 |
| **Web 控制台** | Nginx 后面的 Flask 应用：设备增删改名、启停、吊销，下载 `.conf` 或二维码，实时查看连接状态，检索与导出审计日志。 |
| **正式 HTTPS** | 为 `vpn.<你的域名>` 申请 Let's Encrypt 证书，自动续期，续期后通过部署钩子重载 Nginx。 |
| **GitHub 智能分流** | 客户端配置只把 GitHub 官方 IPv4 段送进隧道，其余流量仍走本地网络。 |
| **IP 库自动更新** | 服务端每小时拉取 `api.github.com/meta` 并重新生成所有客户端配置与二维码；Linux 客户端每小时刷新自己的路由表。永远不用手工维护 CIDR。 |
| **全局模式** | 一条命令在「只走 GitHub」和「全部走隧道」之间切换，并自动豁免 SSH 管理地址与内网段，不会把自己锁在外面。 |
| **安全审计** | JSONL 记录登录、设备生命周期、配置下载、导出、IP 刷新；定时器每 5 分钟快照握手时间、流量与来源地址；`auditd` 监控配置目录；日志保留 90 天。 |
| **照顾容器** | Linux 客户端会自动为 `wg0` 加 MASQUERADE、放行 `DOCKER-USER` 转发并钳制 TCP MSS，容器（包括嵌套的 CI / Agent 容器）无需额外配置即可出海。 |

## 整体结构

```text
  Windows 11 ─┐
  Android    ─┤                                  ┌──▶ github.com / api.github.com
  Ubuntu     ─┼──▶  wg0 (UDP 51820)  ──▶  NAT  ──┤
  macOS      ─┤     10.9.0.0/24                  └──▶ 其余互联网流量
  Linux 主机 ─┘          │
                         │
              ┌──────────┴───────────┐
              │  Nginx :443  HTTPS   │──▶ Flask 控制台 :8080（仅本机监听）
              │  Let's Encrypt       │
              │  auditd + JSONL 日志 │──▶ /var/log/vpn-audit.jsonl
              └──────────────────────┘
```

每个设备都会生成两份配置：

- `*.github.conf` —— **分流模式**：只有 GitHub 的 IPv4 段（外加 `1.1.1.1`、`8.8.8.8` 做 DNS）进隧道。
- `*.full.conf` —— **全局模式**：`0.0.0.0/0`，所有流量走节点。

## 环境要求

- 一台有公网 IPv4、能 root 登录的 Linux 服务器（Ubuntu 20.04+ / Debian 11+ 实测可用）。
- 一个域名或子域，例如 `vpn.example.com`，A 记录指向该服务器。
- 安全组 / 防火墙入站放行：

| 端口 | 协议 | 用途 | 建议来源 |
|---|---|---|---|
| 22 | TCP | SSH 管理 | 自己的 IP |
| 51820 | UDP | WireGuard 数据通道 | `0.0.0.0/0`（客户端会在不同网络间漫游） |
| 443 | TCP | Web 控制台 HTTPS | 自己的 IP，或 `0.0.0.0/0` |
| 80 | TCP | ACME 证书申请与续期 | `0.0.0.0/0` |

- 服务器需能出网访问 `https://api.github.com`（同步 IP 库）与 Let's Encrypt。

## 快速开始

### 1. 克隆并配置

```bash
git clone https://github.com/<you>/easyguard.git
cd easyguard
cp config.env.example config.env
vim config.env
```

`config.env` 是唯一必须改的文件：

```bash
VPN_DOMAIN=vpn.example.com     # 同时用于 HTTPS 证书和客户端 Endpoint
VPN_HOST=203.0.113.10          # 服务器公网 IP
VPN_PORT=51820                 # WireGuard UDP 端口
VPN_SUBNET=10.9.0.0/24         # 隧道网段
VPN_SERVER_ADDR=10.9.0.1       # 服务端在隧道内的地址
VPN_UPLINK=eth0                # 出站 NAT 使用的网卡
```

### 2. 部署服务端

把仓库传到服务器（路径随意，习惯用 `/opt/easyguard`），以 root 执行：

```bash
apt update && apt install -y wireguard qrencode auditd curl jq python3
cd /opt/easyguard
bash server/setup_vpn.sh      # WireGuard + 对等体 + NAT + 审计采集
bash server/setup_webui.sh    # Flask 控制台 + Nginx + HTTPS 证书
```

`setup_webui.sh` 会随机生成一次管理员密码并写入 `/opt/vpn-webui/initial_password.txt`。**首次登录后请立刻在「修改密码」里换掉。**

打开 `https://vpn.example.com`。

### 3. 添加设备

在「设备」页填写设备名与使用人，点击生成。每个设备有独立密钥对、独立的 `/32` 隧道地址，以及上面说的两份配置。

表格里可以直接改名、启用 / 停用、吊销；每个动作都会写入审计，并即时同步到正在运行的 WireGuard 配置，不影响其他设备。

### 4. 客户端导入

| 平台 | 步骤 |
|---|---|
| **Windows 11** | 安装 [WireGuard 官方客户端](https://www.wireguard.com/install/) → *从文件导入隧道* → 选择 `*.github.conf` |
| **Android** | 应用商店安装 WireGuard → *+* → *从二维码扫描* → 扫控制台上的二维码 |
| **iOS / iPadOS** | 与 Android 相同，扫码导入 |
| **Ubuntu / Debian** | `apt install wireguard-tools`，把 `.conf` 放到 `/etc/wireguard/wg0.conf`，再 `systemctl enable --now wg-quick@wg0` |
| **macOS** | App Store 安装后用 `.conf` 导入 |

所有生成的配置里 Endpoint 都是 `vpn.example.com:51820`。不要在客户端写死服务器 IP —— 换 IP 时域名才是活下来的那个。

> 分流模式需要没有被污染的 DNS。生成的配置里已设置 `DNS = 1.1.1.1, 8.8.8.8`，这两个地址本身也会被路由进隧道。

### 5. 让一台 Linux 服务器接入（可选，但推荐）

这是给 CI 机器、构建节点、或者「容器需要访问 GitHub」的应用服务器准备的：

```bash
# 在控制台下载某设备的「全局配置」，连同 GitHub IP 种子一起传到目标机器：
/root/peer2.conf          # 控制台导出的任意 *.full.conf
/root/github_ips.seed     # 每行一个 CIDR，可取自主机的 /etc/wireguard/github_ips.txt

# 目标机器上执行：
cd /opt/easyguard
bash client/setup_client.sh
```

脚本会创建 `Table = off` 的 `wg0`、去掉配置里的 `DNS` 行（不动机器自带的解析器），并启用：

- `vpn-github-routes.service` —— GitHub 段策略路由，附带 NAT、Docker 转发放行与 MSS 钳制
- `vpn-github-update.timer` —— 每小时刷新一次 IP 段

在容器里验证：

```bash
docker exec <容器> curl -sS -o /dev/null -w "%{http_code} %{time_total}s via %{remote_ip}\n" https://api.github.com
```

## GitHub 分流与自动更新

为什么要分流？因为把所有流量都绕到一个远端节点，普通上网会变慢；而大多数人真正需要的是 GitHub、`raw.githubusercontent.com`、`objects.githubusercontent.com` 以及包仓库。

- **服务端**：`vpn-github-ips.timer` 每小时执行 `vpnctl refresh-ips`
  1. 拉取 `https://api.github.com/meta`
  2. 合并 `web` / `git` / `packages` 的 IPv4 段并去重
  3. 重写所有设备的 `.conf` 与二维码
  4. 写入 `github_ips_updated` 审计事件
- **客户端**：`vpn-github-update.timer` 每小时刷新本地路由表，新增的段加进去，下线的段删掉。
- **控制台**：总览页显示当前 IP 段数量与最后更新时间，并提供「立即更新」按钮。

接口拉不到时会保留旧列表，而不是清空路由 —— 网络抖一下不该让隧道瘫痪。

## 全局模式

在任意 Linux 客户端上：

```bash
/usr/local/sbin/vpn-routes.sh global-on    # 开启全局
/usr/local/sbin/vpn-routes.sh global-off   # 回到 GitHub 分流
/usr/local/sbin/vpn-routes.sh status       # 查看模式、路由数、快照
/usr/local/sbin/vpn-routes.sh update       # 立即刷新 IP 段
```

`global-on` 会保留 SSH 来源地址、RFC1918 内网段和隧道端点本身的直连路由。这是刻意的：把管理会话也吞掉的全局隧道，只能去控制台救。

## Web 控制台

| 页面 | 作用 |
|---|---|
| **总览** | 在线/离线数量、总流量、当前接入域名、GitHub IP 段数量与刷新按钮 |
| **设备** | 新增、改名、启停、吊销；下载两种模式的 `.conf`；显示二维码 |
| **安全审计** | 按时间与事件类型筛选，查看来源 IP 与详情，导出 JSONL |
| **修改密码** | 轮换管理员密码（PBKDF2-SHA256，20 万次迭代） |

控制台以非特权用户运行，不直接操作 `wg`，而是通过 sudo 调用 `/usr/local/sbin/vpnctl`，sudoers 只放行 `rebuild`、`status`、`refresh-ips`、`restart` 四个子命令。

## 审计

写入 `/var/log/vpn-audit.jsonl` 的事件类型：

```
admin_login            admin_login_failed     admin_logout
peer_created           peer_renamed           peer_revoked
peer_enabled           peer_disabled
config_downloaded      qr_generated           audit_exported
github_ips_updated     github_ips_refreshed
peer_status            # 每 5 分钟：握手距今、收发流量、接入地址、在线状态
```

查看最近 24 小时的可读摘要：

```bash
/usr/local/sbin/vpn-audit-report.sh
```

`auditd` 规则监控 `/etc/wireguard` 的写入、重命名与删除 —— 就算有人绕过控制台直接改 `wg0.conf`，也会留下记录。日志按天轮转，保留 90 天。

## 目录结构

```text
easyguard/
├── config.env.example          # 唯一必须改的文件
├── server/
│   ├── setup_vpn.sh            # WireGuard、对等体、NAT、审计初始化
│   ├── setup_webui.sh          # Flask 控制台、Nginx、Let's Encrypt
│   ├── vpnctl                  # 供 sudo 调用的特权操作
│   ├── app.py                  # Web 控制台
│   ├── vpn-audit-collect.sh    # 连接状态采集
│   ├── vpn-audit-report.sh     # 命令行审计摘要
│   ├── vpn-github-ips.*        # 每小时刷新 GitHub IP 段
│   ├── vpn-audit.*             # 审计采集定时器
│   ├── nginx-vpn-webui.conf    # HTTPS 反向代理
│   ├── vpn-webui.service       # 控制台服务
│   ├── logrotate-vpn-audit     # 日志保留
│   ├── auditd-vpn.rules        # 配置目录监控
│   └── reload-nginx.sh         # 证书续期钩子
├── client/
│   ├── setup_client.sh         # Linux 客户端 / 网关一键接入
│   ├── vpn-routes.sh           # 分流 / 全局路由
│   ├── vpn-github-routes.service
│   ├── vpn-github-update.service
│   └── vpn-github-update.timer
├── examples/
│   └── client.conf.example     # 占位配置，不含真实密钥
├── README.md                   # 英文
└── README_zh.md                # 中文
```

## 命令速查

```bash
# 服务端
vpnctl rebuild        # 由 registry.json 重新生成 wg0.conf 并热同步
vpnctl status         # 原始的 wg show dump
vpnctl refresh-ips    # 拉取 GitHub IP 段，重写配置与二维码
vpnctl restart        # 重启 wg-quick@wg0

systemctl status vpn-webui vpn-audit.timer vpn-github-ips.timer
tail -f /var/log/vpn-audit.jsonl

# 客户端
/usr/local/sbin/vpn-routes.sh {up|down|update|global-on|global-off|status}
systemctl status wg-quick@wg0 vpn-github-routes vpn-github-update.timer
```

## 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 控制台显示「离线」，客户端显示已连接 | 超过 3 分钟没有流量，握手已过期 | 往隧道里发点流量；`PersistentKeepalive = 25` 一般能避免 |
| 握手成功但页面卡住 | 路径 MTU 不够 | 保持 `MTU = 1380`，并保留 `TCPMSS --clamp-mss-to-pmtu` 规则 |
| `wg-quick` 启动失败 | 钩子脚本没有执行权限，或配置里带了 `DNS =` 行 | `chmod 750 /usr/local/sbin/vpn-routes.sh`；删掉 `DNS` 行 |
| 容器不走隧道 | Docker 的 `FORWARD` 策略默认丢弃 `wg0` 流量 | 重跑 `vpn-routes.sh up`，它会补上 `DOCKER-USER` 放行与 `wg0` MASQUERADE |
| `github.com` 解析到被污染的 IP | 本地解析器问题 | 改用 `1.1.1.1` / `8.8.8.8`，这两个地址本身走隧道 |
| 证书签发失败 | 80 端口被墙或已被 Nginx 占用 | 首次签发时先 `systemctl stop nginx`；确认域名解析指向本机 |
| 打不开控制台 | 安全组没放行 443 | 开放 TCP/443，并检查 `ufw status` |

## 安全建议

- 不要提交真实的 `.conf`、二维码或 `config.env`，`.gitignore` 已经排除，别去破例。
- 管理员密码首次为随机值，登录后立即更换，并把控制台当成对外服务对待。
- 建议把 TCP/443 限制在自己的 IP 段；UDP/51820 必须放开，客户端会漫游。
- 不再使用的设备请「吊销」而不是「停用」—— 吊销会把密钥从运行配置里真正移除。
- 节点本身尽量使用 SSH 密钥登录，关闭密码登录。
- 本项目面向合法的个人与内部网络访问需求，请自行遵守所在地法律法规与单位政策。

## 许可证

MIT —— 按需使用，不提供担保。
