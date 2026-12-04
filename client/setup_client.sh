#!/usr/bin/env bash
# 第二台服务器：WireGuard 客户端 + GitHub 自动分流路由
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$ROOT_DIR/config.env" ]]; then
  set -a
  . "$ROOT_DIR/config.env"
  set +a
fi
DOMAIN="${VPN_DOMAIN:-vpn.example.com}"
HOST_IP="${VPN_HOST:-1.2.3.4}"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq wireguard-tools >/tmp/wg-client-install.log 2>&1 || {
  echo "安装 wireguard-tools 失败"; tail -30 /tmp/wg-client-install.log; exit 1;
}

mkdir -p /etc/wireguard

# 域名直达：避免隧道未建立时解析端点
grep -q "$DOMAIN" /etc/hosts || echo "$HOST_IP $DOMAIN" >> /etc/hosts
printf 'SERVER_IP=%s\n' "$HOST_IP" > /etc/wireguard/vpn.conf
chmod 644 /etc/wireguard/vpn.conf

# 由第一台服务器导出的对等体配置，加入策略路由与路由钩子
python3 - /root/peer2.conf /etc/wireguard/wg0.conf <<'PY'
import sys
src, dst = sys.argv[1:]
out = []
for line in open(src, encoding="utf-8"):
    out.append(line.rstrip("\n"))
    if line.startswith("Address = "):
        out += ["MTU = 1380", "Table = off"]
open(dst, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
chmod 600 /etc/wireguard/wg0.conf

cp /root/github_ips.seed /etc/wireguard/github_ips.seed
chmod 644 /etc/wireguard/github_ips.seed

# 路由管理使用独立 systemd 服务（wg-quick 受 AppArmor 限制不能执行 PostUp）
install -m 644 "$ROOT_DIR/client/vpn-github-routes.service" /etc/systemd/system/vpn-github-routes.service
install -m 644 "$ROOT_DIR/client/vpn-github-update.service" /etc/systemd/system/vpn-github-update.service
install -m 644 "$ROOT_DIR/client/vpn-github-update.timer" /etc/systemd/system/vpn-github-update.timer

systemctl daemon-reload
systemctl enable --now vpn-github-update.timer >/dev/null 2>&1
systemctl enable --now wg-quick@wg0 >/dev/null 2>&1
systemctl enable --now vpn-github-routes.service >/dev/null 2>&1

sleep 3
echo "=== WG ==="
wg show wg0 | head -12
echo "=== ROUTES ==="
/usr/local/sbin/vpn-routes.sh status
echo "=== HOST TEST ==="
curl -sS -o /dev/null -w "github.com HTTP %{http_code} in %{time_total}s via %{remote_ip}\n" --max-time 20 https://github.com
curl -sS -o /dev/null -w "api.github.com HTTP %{http_code} in %{time_total}s via %{remote_ip}\n" --max-time 20 https://api.github.com
echo "CLIENT_SETUP_OK"
