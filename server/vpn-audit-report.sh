#!/usr/bin/env bash
# 命令行审计报告：最近 24 小时
set -euo pipefail
LOG=/var/log/vpn-audit.jsonl
python3 - "$LOG" <<'PY'
import json, sys, datetime, collections

log = sys.argv[1]
try:
    rows = [json.loads(l) for l in open(log, encoding="utf-8") if l.strip()]
except FileNotFoundError:
    print("暂无审计日志")
    sys.exit(0)

cut = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=24)).isoformat()
recent = [r for r in rows if r.get("ts", "") >= cut]

print("=== 最近 24 小时审计摘要 ===")
print("事件总数:", len(recent))
c = collections.Counter(r.get("event", "unknown") for r in recent)
for k, v in c.most_common():
    print(f"  {k}: {v}")

print("\n=== 管理员操作 ===")
for r in recent:
    if str(r.get("event", "")).startswith("admin_") or r.get("event") in ("peer_created", "peer_revoked", "config_downloaded"):
        print(f"  {r.get('ts')} {r.get('event')} actor={r.get('actor','-')} target={r.get('target','-')} ip={r.get('ip','-')}")

print("\n=== 对等体流量（最新快照） ===")
latest = {}
for r in recent:
    if r.get("event") == "peer_status":
        latest[r.get("peer_id")] = r
for pid, r in sorted(latest.items()):
    rx = r.get("rx_bytes", 0) / 1024 / 1024
    tx = r.get("tx_bytes", 0) / 1024 / 1024
    print(f"  {pid:14} {r.get('state',''):6} {r.get('endpoint','-'):24} RX {rx:8.2f} MB  TX {tx:8.2f} MB")
PY
