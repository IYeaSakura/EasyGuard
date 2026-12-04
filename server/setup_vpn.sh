#!/usr/bin/env bash
# WireGuard 基础部署（在服务器端以 root 执行）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$ROOT_DIR/config.env" ]]; then
  set -a
  . "$ROOT_DIR/config.env"
  set +a
fi

WG_DIR=/etc/wireguard
SERVER_ENDPOINT="${VPN_DOMAIN:-vpn.example.com}"
PORT="${VPN_PORT:-51820}"
SERVER_ADDR="${VPN_SERVER_ADDR:-10.9.0.1}"
UPLINK="${VPN_UPLINK:-eth0}"
REGISTRY="$WG_DIR/registry.json"

umask 077
mkdir -p "$WG_DIR/peers" /var/log

# 1. 服务端密钥
if [[ ! -f "$WG_DIR/server_private.key" ]]; then
  wg genkey | tee "$WG_DIR/server_private.key" | wg pubkey > "$WG_DIR/server_public.key"
fi
chmod 600 "$WG_DIR/server_private.key"
chmod 644 "$WG_DIR/server_public.key"
SERVER_PRIV="$(cat "$WG_DIR/server_private.key")"
SERVER_PUB="$(cat "$WG_DIR/server_public.key")"

# 2. GitHub 官方 IPv4 段（web / git / packages 去重）
curl -fsSL --max-time 30 https://api.github.com/meta \
  | python3 -c 'import sys,json; d=json.load(sys.stdin); ips=[]; [ips.extend(d.get(k,[])) for k in ("web","git","packages")]; print("\n".join(sorted({i for i in ips if ":" not in i})))' \
  > "$WG_DIR/github_ips.txt"
[[ -s "$WG_DIR/github_ips.txt" ]] || { echo "获取 GitHub IP 段失败"; exit 1; }

# 3. 生成 3 个初始客户端密钥与配置
PEER_TSV="$(mktemp)"
: > "$PEER_TSV"
i=2
while IFS='|' read -r id label owner; do
  [[ -z "$id" ]] && continue
  priv="$(wg genkey)"
  pub="$(printf '%s' "$priv" | wg pubkey)"
  ip="10.9.0.$i"
  created="$(date -Is)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$label" "$owner" "$ip" "$priv" "$pub" "$created" >> "$PEER_TSV"
  i=$((i+1))
done <<'PEERS'
win11-01|Windows 11 客户端|admin
android-01|Android 客户端|admin
ubuntu-01|Ubuntu 客户端|admin
PEERS

python3 - "$PEER_TSV" "$REGISTRY" "$SERVER_PUB" "$SERVER_ENDPOINT" "$PORT" "$WG_DIR" <<'PY'
import json, os, sys
tsv, registry, server_pub, server_endpoint, port, wgdir = sys.argv[1:]
gh = [x.strip() for x in open(os.path.join(wgdir, "github_ips.txt")) if x.strip()]
rows = []
for line in open(tsv):
    pid, label, owner, ip, priv, pub, created = line.rstrip("\n").split("\t")
    rows.append(dict(id=pid, label=label, owner=owner, ip=ip,
                     private_key=priv, public_key=pub, created_at=created,
                     enabled=True, revoked=False))

def render(row, mode):
    allowed = "0.0.0.0/0" if mode == "full" else ", ".join(gh + ["1.1.1.1/32", "8.8.8.8/32"])
    return (
        "[Interface]\n"
        f"PrivateKey = {row['private_key']}\n"
        f"Address = {row['ip']}/32\n"
        "DNS = 1.1.1.1, 8.8.8.8\n"
        "\n[Peer]\n"
        f"PublicKey = {server_pub}\n"
        f"Endpoint = {server_endpoint}:{port}\n"
        f"AllowedIPs = {allowed}\n"
        "PersistentKeepalive = 25\n"
    )

data = {"peers": rows}
json.dump(data, open(registry, "w"), ensure_ascii=False, indent=2)
for row in rows:
    for mode in ("full", "github"):
        conf = render(row, mode)
        path = os.path.join(wgdir, "peers", f"{row['id']}.{mode}.conf")
        with open(path, "w") as f:
            f.write(conf)
        os.system(f"qrencode -o '{wgdir}/peers/{row['id']}.{mode}.png' -s 6 -m 2 < '{path}'")
PY
rm -f "$PEER_TSV"

# 4. wg0.conf（含 NAT 转发）
cat > "$WG_DIR/wg0.conf" <<EOF
[Interface]
Address = $SERVER_ADDR/24
ListenPort = $PORT
PrivateKey = $SERVER_PRIV
SaveConfig = false
PostUp = sysctl -w net.ipv4.ip_forward=1
PostUp = iptables -A FORWARD -i %i -j ACCEPT
PostUp = iptables -A FORWARD -o %i -j ACCEPT
PostUp = iptables -t nat -A POSTROUTING -o $UPLINK -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT
PostDown = iptables -D FORWARD -o %i -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -o $UPLINK -j MASQUERADE
EOF

python3 - "$REGISTRY" "$WG_DIR/wg0.conf" <<'PY'
import json, sys
reg, conf = sys.argv[1:]
with open(conf, "a") as f:
    for p in json.load(open(reg))["peers"]:
        if p["enabled"] and not p["revoked"]:
            f.write(f"\n# {p['label']} | {p['id']} | owner={p['owner']} | created={p['created_at']}\n")
            f.write("[Peer]\n")
            f.write(f"PublicKey = {p['public_key']}\n")
            f.write(f"AllowedIPs = {p['ip']}/32\n")
PY

chmod 600 "$WG_DIR/wg0.conf" "$REGISTRY"
chmod 700 "$WG_DIR/peers"

# 5. 转发与防火墙
printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/99-vpn.conf
sysctl -w net.ipv4.ip_forward=1 >/dev/null
if command -v ufw >/dev/null 2>&1; then
  ufw allow 22/tcp comment 'SSH' >/dev/null
  ufw allow "$PORT"/udp comment 'WireGuard' >/dev/null
  ufw allow 80/tcp comment 'ACME HTTP-01' >/dev/null
  ufw allow 443/tcp comment 'VPN WebUI HTTPS' >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
fi

# 6. 审计采集
if [[ -d "$ROOT_DIR/server" ]]; then
  install -m 750 "$ROOT_DIR/server/vpn-audit-collect.sh" /usr/local/sbin/vpn-audit-collect.sh
  install -m 750 "$ROOT_DIR/server/vpn-audit-report.sh" /usr/local/sbin/vpn-audit-report.sh
  install -m 644 "$ROOT_DIR/server/vpn-audit.service" /etc/systemd/system/vpn-audit.service
  install -m 644 "$ROOT_DIR/server/vpn-audit.timer" /etc/systemd/system/vpn-audit.timer
  install -m 644 "$ROOT_DIR/server/logrotate-vpn-audit" /etc/logrotate.d/vpn-audit
  install -m 640 "$ROOT_DIR/server/auditd-vpn.rules" /etc/audit/rules.d/vpn.rules
  touch /var/log/vpn-audit.jsonl
  chmod 600 /var/log/vpn-audit.jsonl
  augenrules --load >/dev/null 2>&1 || systemctl restart auditd >/dev/null 2>&1 || true
  systemctl daemon-reload
  systemctl enable --now vpn-audit.timer >/dev/null 2>&1
fi

# 7. 启动
systemctl daemon-reload
systemctl enable --now wg-quick@wg0 >/dev/null 2>&1
sleep 2
systemctl is-active wg-quick@wg0
wg show wg0 | head -20
echo "BASE_SETUP_OK"
