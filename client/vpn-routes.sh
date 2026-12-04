#!/usr/bin/env bash
# 第二台服务器：GitHub 分流路由（自动更新）+ 全局代理切换
set -euo pipefail

[[ -f /etc/wireguard/vpn.conf ]] && source /etc/wireguard/vpn.conf

WG=wg0
STATE=/etc/wireguard/github_routes.txt
SEED=/etc/wireguard/github_ips.seed
MARK=/etc/wireguard/global_mode
SERVER_IP="${SERVER_IP:-1.2.3.4}"

gateway() { ip route show default | awk '/default via/{print $3; exit}'; }

fetch_ips() {
  local tmp
  tmp="$(mktemp)"
  if curl -fsSL --max-time 25 https://api.github.com/meta \
      | jq -r '[.web[], .git[], .packages[]] | map(select(contains(":") | not)) | unique[]' > "$tmp" 2>/dev/null \
      && [[ -s "$tmp" ]]; then
    cat "$tmp"
  else
    cat "$SEED"
  fi
  rm -f "$tmp"
}

update_routes() {
  local new old c
  new="$(mktemp)"
  fetch_ips > "$new"
  [[ -s "$new" ]] || { rm -f "$new"; return 1; }

  if [[ -f "$STATE" ]]; then
    while IFS= read -r c; do
      [[ -z "$c" ]] && continue
      if ! grep -Fxq "$c" "$new"; then
        ip route del "$c" dev "$WG" 2>/dev/null || true
      fi
    done < "$STATE"
  fi

  while IFS= read -r c; do
    [[ -z "$c" ]] && continue
    ip route add "$c" dev "$WG" 2>/dev/null || true
  done < "$new"

  mv "$new" "$STATE"
  echo "$(date -Is) updated $(wc -l < "$STATE") github cidrs"
}

add_dns_routes() {
  ip route add 1.1.1.1/32 dev "$WG" 2>/dev/null || true
  ip route add 8.8.8.8/32 dev "$WG" 2>/dev/null || true
}

add_nat() {
  iptables -t nat -C POSTROUTING -o "$WG" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -o "$WG" -j MASQUERADE
  # 允许 Docker 网桥与隧道之间转发
  iptables -C DOCKER-USER -o "$WG" -j ACCEPT 2>/dev/null \
    || iptables -I DOCKER-USER -o "$WG" -j ACCEPT
  iptables -C DOCKER-USER -i "$WG" -j ACCEPT 2>/dev/null \
    || iptables -I DOCKER-USER -i "$WG" -j ACCEPT
  # 隧道 MTU 较小，钳制 TCP MSS 避免大包卡死
  iptables -t mangle -C FORWARD -o "$WG" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
    || iptables -t mangle -A FORWARD -o "$WG" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
}

case "${1:-status}" in
  up)
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    add_nat
    add_dns_routes
    update_routes
    ;;
  down)
    if [[ -f "$STATE" ]]; then
      while IFS= read -r c; do
        [[ -z "$c" ]] && continue
        ip route del "$c" dev "$WG" 2>/dev/null || true
      done < "$STATE"
      rm -f "$STATE"
    fi
    ip route del 1.1.1.1/32 dev "$WG" 2>/dev/null || true
    ip route del 8.8.8.8/32 dev "$WG" 2>/dev/null || true
    iptables -t nat -D POSTROUTING -o "$WG" -j MASQUERADE 2>/dev/null || true
    iptables -D DOCKER-USER -o "$WG" -j ACCEPT 2>/dev/null || true
    iptables -D DOCKER-USER -i "$WG" -j ACCEPT 2>/dev/null || true
    iptables -t mangle -D FORWARD -o "$WG" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    ;;
  update)
    update_routes
    ;;
  global-on)
    G="$(gateway)"
    [[ -n "$G" ]] || { echo "未找到默认网关"; exit 1; }
    ip route add "$SERVER_IP/32" via "$G" dev eth0 2>/dev/null || true
    # 保持现有 SSH 管理连接不走隧道
    for rip in $(ss -tn state established '( dport = :22 )' 2>/dev/null | awk '{print $5}' | cut -d: -f1 | sort -u); do
      [[ -n "$rip" ]] && ip route add "$rip/32" via "$G" dev eth0 2>/dev/null || true
    done
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
      ip route add "$net" via "$G" dev eth0 2>/dev/null || true
    done
    ip route add default dev "$WG" metric 50 2>/dev/null || true
    touch "$MARK"
    echo "全局代理已开启（SSH 与内网地址已豁免）"
    ;;
  global-off)
    ip route del default dev "$WG" 2>/dev/null || true
    rm -f "$MARK"
    echo "已恢复 GitHub 分流模式"
    ;;
  status)
    if [[ -f "$MARK" ]]; then echo "模式: 全局代理"; else echo "模式: GitHub 分流"; fi
    echo "GitHub 路由数: $([[ -f "$STATE" ]] && wc -l < "$STATE" || echo 0)"
    echo "最后更新: $([[ -f "$STATE" ]] && stat -c %y "$STATE" || echo '-')"
    ip route show dev "$WG" | head -8
    ;;
  *)
    echo "usage: vpn-routes.sh {up|down|update|global-on|global-off|status}" >&2
    exit 2
    ;;
esac
