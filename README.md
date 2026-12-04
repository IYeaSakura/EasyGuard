# EasyGuard

**A self-hosted WireGuard node you can stand up in one sitting — server scripts, a web console, cross-platform client configs, GitHub-only smart routing, and an audit trail you can actually read.**

[中文说明](README_zh.md) · [Features](#features) · [Quick start](#quick-start) · [Troubleshooting](#troubleshooting)

---

> ### Can't tell a CIDR from a CDN?
>
> That's fine. Clone this repo, drop it into your favourite coding agent (WorkBuddy, Claude Code, Codex — whatever is sitting on your desktop), and say:
>
> **"Deploy this for me."**
>
> The agent will read this README, fill in `config.env`, run the two installers over SSH, pull the client configs back to your laptop, and tell you what to click. You bring a domain name; the agent brings the patience.
>
> The rest of this document is for people who insist on doing it by hand — and for agents that want to know exactly what "done" looks like.

---

## Features

| | |
|---|---|
| **One-command server** | `server/setup_vpn.sh` installs WireGuard, generates keys, peers, NAT and firewall rules, and enables `wg-quick@wg0` on boot. |
| **Web console** | Flask app behind Nginx: create / rename / enable / disable / revoke devices, download `.conf` or QR codes, watch live peer status, browse and export audit logs. |
| **Real HTTPS** | Let's Encrypt certificate for `vpn.<your-domain>`, auto-renewed, with a deploy hook that reloads Nginx. |
| **GitHub-only routing** | Client configs route only GitHub's official IPv4 ranges through the tunnel, so normal traffic keeps using the local network. |
| **Self-refreshing IP ranges** | Server pulls `api.github.com/meta` hourly and regenerates every peer config + QR; Linux clients refresh their own routing table hourly. No manual CIDR maintenance, ever. |
| **Global mode** | One command flips a Linux client between GitHub-only split tunneling and full-tunnel — with your SSH session and private ranges excluded so you don't lock yourself out. |
| **Audit trail** | JSONL events for logins, device lifecycle, config downloads, exports and IP refreshes. A timer snapshots handshake time, bytes and source address every 5 minutes. `auditd` watches the WireGuard config directory. 90-day retention via logrotate. |
| **Docker-aware** | The Linux client adds MASQUERADE for `wg0`, opens `DOCKER-USER` forwarding and clamps TCP MSS, so containers (including nested CI/agent containers) egress through the tunnel without extra plumbing. |

## How it fits together

```text
  Windows 11 ─┐
  Android    ─┤                                  ┌──▶ github.com / api.github.com
  Ubuntu     ─┼──▶  wg0 (UDP 51820)  ──▶  NAT  ──┤
  macOS      ─┤     10.9.0.0/24                  └──▶ the rest of the internet
  Linux box  ─┘          │
                         │
              ┌──────────┴───────────┐
              │  Nginx :443  HTTPS   │──▶ Flask console :8080 (localhost only)
              │  Let's Encrypt       │
              │  auditd + JSONL logs │──▶ /var/log/vpn-audit.jsonl
              └──────────────────────┘
```

Two client profiles are generated for every device:

- `*.github.conf` — **split tunnel**: only GitHub IPv4 ranges (plus `1.1.1.1`, `8.8.8.8` for DNS) enter the tunnel.
- `*.full.conf` — **full tunnel**: `0.0.0.0/0`, everything goes through the node.

## Requirements

- A Linux server (Ubuntu 20.04+ / Debian 11+ tested) with root access and a public IPv4 address.
- A domain or subdomain, e.g. `vpn.example.com`, with an A record pointing at that server.
- Security group / firewall inbound rules:

| Port | Protocol | Purpose | Suggested source |
|---|---|---|---|
| 22 | TCP | SSH administration | Your own IP |
| 51820 | UDP | WireGuard data channel | `0.0.0.0/0` (clients roam between networks) |
| 443 | TCP | Web console over HTTPS | Your IP, or `0.0.0.0/0` |
| 80 | TCP | ACME certificate issue + renewal | `0.0.0.0/0` |

- Outbound access to `https://api.github.com` (for the IP range sync) and to Let's Encrypt.

## Quick start

### 1. Clone and configure

```bash
git clone https://github.com/<you>/easyguard.git
cd easyguard
cp config.env.example config.env
$EDITOR config.env
```

`config.env` is the only file you must touch:

```bash
VPN_DOMAIN=vpn.example.com     # used for HTTPS cert AND the client Endpoint
VPN_HOST=203.0.113.10          # public IP of the server
VPN_PORT=51820                 # WireGuard UDP port
VPN_SUBNET=10.9.0.0/24         # tunnel network
VPN_SERVER_ADDR=10.9.0.1       # server's address inside the tunnel
VPN_UPLINK=eth0                # NIC used for outbound NAT
```

### 2. Deploy the server

Copy the repo to the server (any path works, `/opt/easyguard` is a good default) and run, as root:

```bash
apt update && apt install -y wireguard qrencode auditd curl jq python3
cd /opt/easyguard
bash server/setup_vpn.sh      # WireGuard + peers + NAT + audit collection
bash server/setup_webui.sh    # Flask console + Nginx + HTTPS certificate
```

`setup_webui.sh` prints a randomly generated admin password once and stores it in `/opt/vpn-webui/initial_password.txt`. **Change it in the console right after your first login.**

Open `https://vpn.example.com`.

### 3. Create devices

In **Devices**, enter a device name and an owner, then hit *Generate*. Each device gets its own key pair, a `/32` tunnel address, and both profiles.

The table lets you rename a device inline, enable/disable it, or revoke it — every action is written to the audit log and the live WireGuard config is re-synced without dropping other peers.

### 4. Import on the client

| Platform | Steps |
|---|---|
| **Windows 11** | Install the official [WireGuard client](https://www.wireguard.com/install/) → *Import tunnel(s) from file* → pick `*.github.conf`. |
| **Android** | Install WireGuard from the Play Store → *+* → *Scan from QR code* → scan the QR shown in the console. |
| **iOS / iPadOS** | Same as Android, scan the QR code. |
| **Ubuntu / Debian** | `apt install wireguard-tools`, copy the `.conf` to `/etc/wireguard/wg0.conf`, then `systemctl enable --now wg-quick@wg0`. |
| **macOS** | Install from the App Store, import the `.conf` file. |

Every generated config points at `vpn.example.com:51820`. Never hard-code the server IP in a client — the domain is what survives an IP change.

> Split-tunnel clients need DNS that isn't poisoned. The generated configs set `DNS = 1.1.1.1, 8.8.8.8`, and those two addresses are routed into the tunnel.

### 5. Put a Linux server on the tunnel (optional but recommended)

This is the case for CI boxes, build agents, or app servers whose **containers** need GitHub:

```bash
# On the EasyGuard host (or via the console), download the FULL profile of a device
# and copy it plus a seed of GitHub ranges to the target machine:
/root/peer2.conf          # any *.full.conf from the console
/root/github_ips.seed     # one CIDR per line, e.g. from /etc/wireguard/github_ips.txt

# On the target machine:
cd /opt/easyguard
bash client/setup_client.sh
```

The script builds `wg0` with `Table = off`, strips the `DNS` line (so the host resolver is untouched), and enables:

- `vpn-github-routes.service` — policy routes for GitHub ranges, plus NAT, Docker forwarding and MSS clamping
- `vpn-github-update.timer` — refreshes the range list every hour

Verify from inside a container:

```bash
docker exec <container> curl -sS -o /dev/null -w "%{http_code} %{time_total}s via %{remote_ip}\n" https://api.github.com
```

## GitHub routing and auto-refresh

Why split at all? Because routing every packet through a distant node makes ordinary browsing slower, and most people only need GitHub, `raw.githubusercontent.com`, `objects.githubusercontent.com` and the package registries.

- **Server side** — `vpn-github-ips.timer` runs `vpnctl refresh-ips` hourly:
  1. fetch `https://api.github.com/meta`
  2. merge the IPv4 ranges from `web`, `git` and `packages`, deduplicated
  3. rewrite every peer's `.conf` and QR code
  4. append a `github_ips_updated` audit event
- **Client side** — `vpn-github-update.timer` refreshes the local routing table hourly, adding new ranges and removing retired ones.
- **Console** — the dashboard shows the current range count and last refresh time, with a *Refresh now* button.

If the API is unreachable the script keeps the previous list rather than wiping your routes — a dead network never means a dead tunnel.

## Global mode

On any Linux client:

```bash
/usr/local/sbin/vpn-routes.sh global-on    # full tunnel
/usr/local/sbin/vpn-routes.sh global-off   # back to GitHub-only
/usr/local/sbin/vpn-routes.sh status       # current mode, route count, snapshot
/usr/local/sbin/vpn-routes.sh update       # force a range refresh
```

`global-on` keeps direct routes for your SSH source address, RFC1918 ranges and the tunnel endpoint itself. That is deliberate: a full tunnel that swallows your management session is a full tunnel you can only fix from the console.

## Web console

| Page | What it does |
|---|---|
| **Overview** | Online/offline counts, total traffic, current endpoint, GitHub range count, refresh button. |
| **Devices** | Add, rename, enable/disable, revoke; download `.conf` for either profile; show QR codes. |
| **Audit** | Filter by time and event type, inspect source IP and detail, export as JSONL. |
| **Password** | Rotate the admin password (PBKDF2-SHA256, 200k iterations). |

The console runs as an unprivileged user and never touches `wg` directly — it shells out to `/usr/local/sbin/vpnctl` through a narrowly scoped sudoers entry (`rebuild`, `status`, `refresh-ips`, `restart` only).

## Audit

Event types written to `/var/log/vpn-audit.jsonl`:

```
admin_login            admin_login_failed     admin_logout
peer_created           peer_renamed           peer_revoked
peer_enabled           peer_disabled
config_downloaded      qr_generated           audit_exported
github_ips_updated     github_ips_refreshed
peer_status            # every 5 min: handshake age, rx/tx, endpoint, online state
```

Human-readable summary of the last 24 hours:

```bash
/usr/local/sbin/vpn-audit-report.sh
```

`auditd` rules watch `/etc/wireguard` for writes, renames and deletions, so an out-of-band edit to `wg0.conf` is recorded even if nobody used the console. Logs rotate daily and are kept for 90 days.

## Repository layout

```text
easyguard/
├── config.env.example          # the only file you must edit
├── server/
│   ├── setup_vpn.sh            # WireGuard, peers, NAT, audit bootstrap
│   ├── setup_webui.sh          # Flask console, Nginx, Let's Encrypt
│   ├── vpnctl                  # privileged operations called via sudo
│   ├── app.py                  # web console
│   ├── vpn-audit-collect.sh    # peer status snapshot
│   ├── vpn-audit-report.sh     # CLI audit summary
│   ├── vpn-github-ips.*        # hourly GitHub range refresh
│   ├── vpn-audit.*             # audit collection timer
│   ├── nginx-vpn-webui.conf    # HTTPS reverse proxy
│   ├── vpn-webui.service       # console unit
│   ├── logrotate-vpn-audit     # retention
│   ├── auditd-vpn.rules        # config-directory watch
│   └── reload-nginx.sh         # certificate renewal hook
├── client/
│   ├── setup_client.sh         # Linux client / gateway bootstrap
│   ├── vpn-routes.sh           # split / global routing
│   ├── vpn-github-routes.service
│   ├── vpn-github-update.service
│   └── vpn-github-update.timer
├── examples/
│   └── client.conf.example     # placeholder config, no real keys
├── README.md                   # English
└── README_zh.md                # 中文
```

## Command cheat sheet

```bash
# server
vpnctl rebuild        # regenerate wg0.conf from registry.json and sync live
vpnctl status         # raw `wg show dump`
vpnctl refresh-ips    # pull GitHub ranges, rewrite configs + QR codes
vpnctl restart        # restart wg-quick@wg0

systemctl status vpn-webui vpn-audit.timer vpn-github-ips.timer
tail -f /var/log/vpn-audit.jsonl

# client
/usr/local/sbin/vpn-routes.sh {up|down|update|global-on|global-off|status}
systemctl status wg-quick@wg0 vpn-github-routes vpn-github-update.timer
```

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Console says *offline*, client says *connected* | No traffic for >3 minutes, so the handshake is stale | Ping something through the tunnel; `PersistentKeepalive = 25` normally prevents this |
| Handshake succeeds but pages hang | MTU too large for the path | Keep `MTU = 1380` and the `TCPMSS --clamp-mss-to-pmtu` rule |
| `wg-quick` fails on start | Hook script not executable, or `DNS =` line present on a headless host | `chmod 750 /usr/local/sbin/vpn-routes.sh`; remove the `DNS` line |
| Containers ignore the tunnel | Docker's `FORWARD` policy drops `wg0` traffic | Re-run `vpn-routes.sh up`; it inserts the `DOCKER-USER` accepts and `wg0` MASQUERADE |
| `github.com` resolves to a poisoned IP | Local resolver | Use `1.1.1.1` / `8.8.8.8`, both of which are routed into the tunnel |
| Certificate not issued | Port 80 blocked, or Nginx already bound to it | `systemctl stop nginx` during the first issue; DNS must resolve to this host |
| Cannot reach the console | Security group missing 443 | Open TCP/443, and check `ufw status` |

## Security notes

- Never commit real `.conf` files, QR codes or `config.env` — `.gitignore` already excludes them, keep it that way.
- The admin password is random on first boot; rotate it immediately and treat the console as an internet-facing service.
- Consider restricting TCP/443 to your own IPs. UDP/51820 must stay open — clients roam.
- Revoke devices you no longer use instead of leaving them disabled; revocation deletes the key from the live config.
- Prefer SSH keys over password login on the node itself.
- This project exists for legitimate personal and internal network access. You are responsible for complying with the laws and policies that apply to you.

## License

MIT — do what you need, no warranty.
