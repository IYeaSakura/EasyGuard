#!/usr/bin/env bash
# WebUI 部署：Python 服务 + sudo 受控调用 + Nginx HTTPS
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$ROOT_DIR/config.env" ]]; then
  set -a
  . "$ROOT_DIR/config.env"
  set +a
fi

APP=/opt/vpn-webui
DOMAIN="${VPN_DOMAIN:-vpn.example.com}"
PORT="${VPN_PORT:-51820}"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq nginx certbot python3-venv python3-pip sudo openssl >/tmp/webui-install.log 2>&1 || {
  echo "安装依赖失败"; tail -40 /tmp/webui-install.log; exit 1;
}

id -u vpnweb >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d "$APP" vpnweb
mkdir -p "$APP" /etc/ssl/vpn-webui /var/www/html/.well-known/acme-challenge
chown -R vpnweb:vpnweb "$APP"

python3 -m venv "$APP/venv"
"$APP/venv/bin/pip" install -q --upgrade pip
"$APP/venv/bin/pip" install -q flask waitress qrcode pillow

# 初始管理员密码（随机生成，仅此一次明文输出）
ADMIN_PW="$(python3 -c 'import secrets; print(secrets.token_urlsafe(12))')"
python3 - "$APP/config.json" "$ADMIN_PW" <<'PY'
import hashlib, json, os, secrets, sys
path, pw = sys.argv[1], sys.argv[2]
salt = secrets.token_hex(16)
dk = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 200000)
json.dump({"secret_key": secrets.token_hex(32),
           "password_hash": salt + ":" + dk.hex(),
           "domain": os.environ.get("VPN_DOMAIN", "vpn.example.com"),
           "port": int(os.environ.get("VPN_PORT", "51820"))},
          open(path, "w"), indent=2)
PY
chmod 640 "$APP/config.json"
chown vpnweb:vpnweb "$APP/config.json"
echo "$ADMIN_PW" > "$APP/initial_password.txt"
chmod 600 "$APP/initial_password.txt"
echo "INITIAL_ADMIN_PASSWORD: $ADMIN_PW"

# 权限：WebUI 用户可读写注册表与审计日志，可读取公钥与 GitHub 段
chgrp vpnweb /etc/wireguard /etc/wireguard/registry.json /var/log/vpn-audit.jsonl
chmod 750 /etc/wireguard
chmod 660 /etc/wireguard/registry.json /var/log/vpn-audit.jsonl
chmod 644 /etc/wireguard/server_public.key /etc/wireguard/github_ips.txt

# vpnctl 模板与 sudo 白名单
awk '/^\[Peer\]/{exit} {print}' /etc/wireguard/wg0.conf > /etc/wireguard/wg0.conf.tmpl
chmod 640 /etc/wireguard/wg0.conf.tmpl
echo 'vpnweb ALL=(root) NOPASSWD: /usr/local/sbin/vpnctl' > /etc/sudoers.d/vpn-webui
chmod 440 /etc/sudoers.d/vpn-webui
visudo -c >/dev/null

# WebUI 代码、受控操作脚本与 systemd 单元
install -m 644 "$ROOT_DIR/server/app.py" "$APP/app.py"
chown vpnweb:vpnweb "$APP/app.py"
install -m 750 "$ROOT_DIR/server/vpnctl" /usr/local/sbin/vpnctl
install -m 644 "$ROOT_DIR/server/vpn-webui.service" /etc/systemd/system/vpn-webui.service

# 证书续期后自动重载 nginx
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
install -m 750 "$ROOT_DIR/server/reload-nginx.sh" /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

# Nginx 站点配置（server_name 换成实际域名，避免落在默认站点上）
install -m 644 "$ROOT_DIR/server/nginx-vpn-webui.conf" /etc/nginx/sites-available/vpn-webui
sed -i "s/server_name _;/server_name ${DOMAIN};/g" /etc/nginx/sites-available/vpn-webui

# HTTPS 证书：优先 Let's Encrypt，失败则自签名（待 80 端口放行后可重签）
# certbot --standalone 需要独占 80 端口，先把 nginx 停掉（文件末尾会重新启动）
systemctl stop nginx >/dev/null 2>&1 || true
if certbot certonly --standalone --non-interactive --agree-tos \
    --register-unsafely-without-email -d "$DOMAIN" >/tmp/certbot.log 2>&1; then
  ln -sf "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" /etc/ssl/vpn-webui/fullchain.pem
  ln -sf "/etc/letsencrypt/live/$DOMAIN/privkey.pem" /etc/ssl/vpn-webui/privkey.pem
  echo "CERT_LE_OK"
else
  openssl req -x509 -nodes -newkey rsa:2048 -days 365 -subj "/CN=$DOMAIN" \
    -addext "subjectAltName=DNS:$DOMAIN" \
    -keyout /etc/ssl/vpn-webui/privkey.pem \
    -out /etc/ssl/vpn-webui/fullchain.pem >/dev/null 2>&1
  echo "CERT_SELF_SIGNED (详见 /tmp/certbot.log)"
fi
chmod 600 /etc/ssl/vpn-webui/privkey.pem

# Nginx
ln -sf /etc/nginx/sites-available/vpn-webui /etc/nginx/sites-enabled/vpn-webui
rm -f /etc/nginx/sites-enabled/default
nginx -t

# GitHub IP 库每小时自动刷新
install -m 644 "$ROOT_DIR/server/vpn-github-ips.service" /etc/systemd/system/vpn-github-ips.service
install -m 644 "$ROOT_DIR/server/vpn-github-ips.timer" /etc/systemd/system/vpn-github-ips.timer

systemctl daemon-reload
systemctl enable --now vpn-github-ips.timer >/dev/null 2>&1
systemctl enable --now vpn-webui >/dev/null 2>&1
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx

sleep 2
echo "=== SERVICE ==="
systemctl is-active vpn-webui
systemctl is-active nginx
echo "=== LOCAL TESTS ==="
curl -sS -o /dev/null -w "127.0.0.1:8080 -> %{http_code}\n" http://127.0.0.1:8080/login
curl -ksS -o /dev/null -w "https://$DOMAIN -> %{http_code}\n" \
  --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/login"
echo "WEBUI_SETUP_OK"
