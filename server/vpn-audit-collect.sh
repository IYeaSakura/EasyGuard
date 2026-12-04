#!/usr/bin/env bash
# 采集 WireGuard 对等体连接状态，追加 JSONL 审计日志
set -euo pipefail
REG=/etc/wireguard/registry.json
LOG=/var/log/vpn-audit.jsonl
TS="$(date -Is)"

python3 - "$REG" "$LOG" "$TS" <<'PY'
import json, sys, subprocess, time

reg_path, log_path, ts = sys.argv[1:]
now = int(time.time())
registry = json.load(open(reg_path, encoding="utf-8"))
peers = {p["public_key"]: p for p in registry.get("peers", [])}

try:
    lines = subprocess.check_output(["wg", "show", "wg0", "dump"], text=True).splitlines()[1:]
except Exception:
    lines = []

events = []
for line in lines:
    f = line.split("\t")
    if len(f) < 8:
        continue
    pub, endpoint, allowed, handshake, rx, tx = f[0], f[2], f[3], f[4], f[5], f[6]
    peer = peers.get(pub)
    if not peer:
        events.append({"ts": ts, "event": "unknown_peer", "public_key": pub,
                       "endpoint": endpoint, "detail": "peer present in wg but missing from registry"})
        continue
    try:
        hs_ts = int(handshake)
        ago = now - hs_ts if hs_ts > 0 else None
    except (TypeError, ValueError):
        ago = None
    if ago is None or ago < 0:
        state = "never"
    elif ago <= 180:
        state = "active"
    else:
        state = "stale"
    events.append({
        "ts": ts, "event": "peer_status", "peer_id": peer["id"],
        "user": peer.get("owner", ""), "label": peer.get("label", ""),
        "public_key": pub, "tunnel_ip": peer.get("ip", ""),
        "endpoint": endpoint, "last_handshake_ago": ago,
        "rx_bytes": int(rx or 0), "tx_bytes": int(tx or 0), "state": state,
    })

events.append({"ts": ts, "event": "collect", "peer_total": len(peers),
               "peer_online": sum(1 for e in events if e.get("state") == "active")})

with open(log_path, "a", encoding="utf-8") as fh:
    for e in events:
        fh.write(json.dumps(e, ensure_ascii=False) + "\n")
PY
