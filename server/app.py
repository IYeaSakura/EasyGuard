#!/usr/bin/env python3
"""VPN WebUI：对等体管理、配置下载与安全审计。"""
import datetime
import hashlib
import hmac
import io
import json
import os
import secrets
import subprocess
import time

import qrcode
from flask import (Flask, Response, jsonify, redirect, render_template_string,
                   request, send_file, session, url_for)

APP_DIR = "/opt/vpn-webui"
CONFIG_PATH = os.path.join(APP_DIR, "config.json")
REG_PATH = "/etc/wireguard/registry.json"
GH_IPS_PATH = "/etc/wireguard/github_ips.txt"
AUDIT_LOG = "/var/log/vpn-audit.jsonl"
VPNCTL = "/usr/local/sbin/vpnctl"

app = Flask(__name__)
config = json.load(open(CONFIG_PATH, encoding="utf-8"))
SERVER_ENDPOINT = config.get("domain", "vpn.example.com")
SERVER_PORT = int(config.get("port", 51820))
app.secret_key = config["secret_key"]

_failed = {}


def client_ip():
    return request.headers.get("X-Real-IP") or request.headers.get("X-Forwarded-For", "").split(",")[0].strip() or request.remote_addr or "-"


def audit(event, **fields):
    rec = {
        "ts": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
        "event": event,
    }
    rec.update(fields)
    with open(AUDIT_LOG, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, ensure_ascii=False) + "\n")


def hash_pw(pw, salt=None):
    salt = salt or secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 200000)
    return salt + ":" + dk.hex()


def verify_pw(pw, stored):
    try:
        salt, expected = stored.split(":", 1)
        return hmac.compare_digest(hash_pw(pw, salt).split(":", 1)[1], expected)
    except Exception:
        return False


def load_reg():
    with open(REG_PATH, encoding="utf-8") as fh:
        return json.load(fh)


def save_reg(data):
    with open(REG_PATH, "w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)


def vpnctl(action):
    return subprocess.check_output(["sudo", "-n", VPNCTL, action], text=True, timeout=30)


def wg_status():
    stats = {}
    try:
        out = vpnctl("status")
    except Exception:
        return stats
    for line in out.splitlines()[1:]:
        f = line.split("\t")
        if len(f) >= 8:
            try:
                rx, tx = int(f[5] or 0), int(f[6] or 0)
            except ValueError:
                rx = tx = 0
            stats[f[0]] = {"endpoint": f[2], "handshake": f[4], "rx": rx, "tx": tx}
    return stats


def peer_stats(peer, stats):
    s = stats.get(peer["public_key"], {})
    hs = s.get("handshake", "0")
    now = int(time.time())
    try:
        hs_ts = int(hs)
    except (TypeError, ValueError):
        hs_ts = 0
    ago = now - hs_ts if hs_ts > 0 else -1
    if hs_ts <= 0 or ago < 0:
        state = "未连接"
    elif ago <= 180:
        state = "在线"
    else:
        state = "离线"
    return {
        "state": state,
        "endpoint": s.get("endpoint", "-"),
        "rx": s.get("rx", 0),
        "tx": s.get("tx", 0),
        "ago": ago,
    }


def build_conf(peer, mode):
    with open(GH_IPS_PATH, encoding="utf-8") as fh:
        gh = [x.strip() for x in fh if x.strip()]
    allowed = "0.0.0.0/0" if mode == "full" else ", ".join(gh + ["1.1.1.1/32", "8.8.8.8/32"])
    server_pub = open("/etc/wireguard/server_public.key", encoding="utf-8").read().strip()
    return (
        "[Interface]\n"
        f"PrivateKey = {peer['private_key']}\n"
        f"Address = {peer['ip']}/32\n"
        "DNS = 1.1.1.1, 8.8.8.8\n"
        "\n[Peer]\n"
        f"PublicKey = {server_pub}\n"
        f"Endpoint = {SERVER_ENDPOINT}:{SERVER_PORT}\n"
        f"AllowedIPs = {allowed}\n"
        "PersistentKeepalive = 25\n"
    )


BASE = """
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>VPN 管理控制台</title>
<style>
:root{--bg:#0e1117;--panel:#161b22;--line:#30363d;--fg:#e6edf3;--mut:#8b949e;--ac:#2f81f7;--ok:#3fb950;--warn:#d29922;--bad:#f85149}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.6 -apple-system,"Segoe UI",Roboto,"Microsoft YaHei",sans-serif}
a{color:var(--ac);text-decoration:none}a:hover{text-decoration:underline}
.wrap{max-width:1180px;margin:0 auto;padding:24px}
header{display:flex;align-items:center;justify-content:space-between;border-bottom:1px solid var(--line);padding-bottom:14px;margin-bottom:20px}
h1{font-size:20px;margin:0}h2{font-size:16px;margin:0 0 12px}
nav a{margin-right:18px;color:var(--mut)}nav a.on{color:var(--fg);font-weight:600}
.card{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:18px;margin-bottom:18px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:14px}
.stat{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:14px}
.stat b{display:block;font-size:24px;margin-top:4px}
table{width:100%;border-collapse:collapse}th,td{text-align:left;padding:9px 10px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--mut);font-weight:500}tr:hover td{background:#1c2128}
.tag{display:inline-block;padding:1px 8px;border-radius:10px;font-size:12px}.tag.on{background:#12331f;color:var(--ok)}.tag.off{background:#3a2b12;color:var(--warn)}.tag.never{background:#30363d;color:var(--mut)}
.btn{display:inline-block;background:var(--ac);color:#fff;border:0;border-radius:6px;padding:7px 13px;cursor:pointer;font-size:13px}
.btn:hover{text-decoration:none;opacity:.9}.btn.gray{background:#30363d}.btn.red{background:var(--bad)}
input,select{background:#0d1117;border:1px solid var(--line);color:var(--fg);border-radius:6px;padding:8px 10px;font:inherit}
label{display:block;margin:10px 0 4px;color:var(--mut)}
.msg{background:#12331f;border:1px solid #2ea043;padding:10px 14px;border-radius:6px;margin-bottom:14px;color:var(--ok)}
code{background:#0d1117;padding:2px 5px;border-radius:4px}
.small{color:var(--mut);font-size:12px}
</style></head><body><div class="wrap">
<header><h1>VPN 管理控制台 <span class="small">{{ domain }}</span></h1>
<nav>
<a href="/" class="{{ 'on' if active=='dash' else '' }}">总览</a>
<a href="/peers" class="{{ 'on' if active=='peers' else '' }}">设备</a>
<a href="/audit" class="{{ 'on' if active=='audit' else '' }}">安全审计</a>
<a href="/password" class="{{ 'on' if active=='pwd' else '' }}">修改密码</a>
<a href="/logout">退出</a>
</nav></header>
{{ body|safe }}
</div></body></html>
"""


def page(body, **ctx):
    ctx["domain"] = SERVER_ENDPOINT
    return render_template_string(BASE, body=render_template_string(body, **ctx), **ctx)


@app.before_request
def gate():
    if request.path in ("/login", "/static/favicon.ico"):
        return None
    if not session.get("auth"):
        return redirect(url_for("login"))
    return None


@app.after_request
def headers(resp):
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["Referrer-Policy"] = "no-referrer"
    resp.headers["Content-Security-Policy"] = "default-src 'self'; img-src 'self' data:; style-src 'unsafe-inline'"
    return resp


@app.route("/login", methods=["GET", "POST"])
def login():
    err = None
    if request.method == "POST":
        ip = client_ip()
        now = time.time()
        _failed[ip] = [t for t in _failed.get(ip, []) if now - t < 600]
        if len(_failed[ip]) >= 5:
            audit("admin_login_failed", actor="admin", ip=ip, detail="rate limited")
            return "登录尝试过多，请 10 分钟后再试", 429
        if verify_pw(request.form.get("password", ""), config["password_hash"]):
            session.clear()
            session["auth"] = True
            session["login_at"] = now
            _failed.pop(ip, None)
            audit("admin_login", actor="admin", ip=ip, detail="success")
            return redirect(url_for("dashboard"))
        _failed[ip].append(now)
        audit("admin_login_failed", actor="admin", ip=ip, detail="bad password")
        err = "密码错误"
    return render_template_string("""<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>登录 - VPN 控制台</title>
<style>body{background:#0e1117;color:#e6edf3;font:14px -apple-system,"Microsoft YaHei",sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center}
.box{background:#161b22;border:1px solid #30363d;padding:28px;border-radius:10px;width:340px}
input{width:100%;padding:10px;background:#0d1117;border:1px solid #30363d;color:#e6edf3;border-radius:6px;margin-top:8px}
button{width:100%;margin-top:16px;padding:10px;background:#2f81f7;color:#fff;border:0;border-radius:6px;cursor:pointer}
p{color:#8b949e}h1{font-size:18px;margin:0 0 18px}.e{color:#f85149}</style></head><body>
<form class="box" method="post"><h1>VPN 管理控制台</h1><label>管理员密码</label>
<input type="password" name="password" autofocus required>
{% if err %}<p class="e">{{ err }}</p>{% endif %}
<button type="submit">登录</button></form></body></html>""", err=err)


@app.route("/logout")
def logout():
    audit("admin_logout", actor="admin", ip=client_ip())
    session.clear()
    return redirect(url_for("login"))


@app.route("/")
def dashboard():
    peers = [p for p in load_reg()["peers"] if not p.get("revoked")]
    stats = wg_status()
    rows = []
    for p in peers:
        s = peer_stats(p, stats)
        rows.append(dict(p, **s))
    online = sum(1 for r in rows if r["state"] == "在线")
    total_rx = sum(r["rx"] for r in rows)
    total_tx = sum(r["tx"] for r in rows)
    try:
        ip_count = sum(1 for line in open(GH_IPS_PATH, encoding="utf-8") if line.strip())
        ip_updated = datetime.datetime.fromtimestamp(
            os.path.getmtime(GH_IPS_PATH)).astimezone().isoformat(timespec="seconds")
    except OSError:
        ip_count, ip_updated = 0, "未知"
    body = """
    {% if ok %}<div class="msg">{{ ok }}</div>{% endif %}
    <div class="grid">
      <div class="stat">服务状态<b style="color:var(--ok)">运行中</b></div>
      <div class="stat">接入域名<b style="font-size:16px;word-break:break-all;line-height:1.3">{{ endpoint }}</b><span class="small">UDP {{ port }}</span></div>
      <div class="stat">设备总数<b>{{ rows|length }}</b></div>
      <div class="stat">当前在线<b>{{ online }}</b></div>
      <div class="stat">累计下行<b>{{ '%.1f'|format(total_rx/1048576) }} MB</b></div>
      <div class="stat">累计上行<b>{{ '%.1f'|format(total_tx/1048576) }} MB</b></div>
    </div>
    <div class="card" style="margin-top:18px"><h2>设备概览</h2>
    <table><tr><th>设备</th><th>使用人</th><th>隧道 IP</th><th>状态</th><th>接入地址</th><th>流量</th></tr>
    {% for r in rows %}<tr>
      <td>{{ r.label }}<div class="small">{{ r.id }}</div></td><td>{{ r.owner }}</td><td>{{ r.ip }}</td>
      <td><span class="tag {{ 'on' if r.state=='在线' else ('off' if r.state=='离线' else 'never') }}">{{ r.state }}</span></td>
      <td class="small">{{ r.endpoint }}</td>
      <td class="small">↓{{ '%.1f'|format(r.rx/1048576) }} MB ↑{{ '%.1f'|format(r.tx/1048576) }} MB</td>
    </tr>{% endfor %}</table></div>
    <div class="card"><h2>GitHub IP 库</h2>
    <p>当前 <b>{{ ip_count }}</b> 条 IPv4 段　<span class="small">最后更新：{{ ip_updated }}</span></p>
    <form method="post" action="/github-ips/refresh" style="margin-top:10px">
      <button class="btn" type="submit">立即更新</button>
    </form>
    <p class="small" style="margin-top:10px">服务端每小时自动同步 GitHub 官方 IP 段，并同步刷新所有客户端配置与二维码。</p></div>
    <div class="card"><h2>快速开始</h2>
    <p>在「设备」页面下载对应模式的配置：<code>github</code> 模式仅让 GitHub 相关流量走 VPN，<code>full</code> 模式为全局代理。</p>
    <p class="small">Android 可直接用页面上的二维码导入；Win11 / Ubuntu 下载 .conf 文件导入。</p></div>
    """
    return page(body, active="dash", rows=rows, online=online, total_rx=total_rx,
                total_tx=total_tx, endpoint=SERVER_ENDPOINT, port=SERVER_PORT,
                ip_count=ip_count, ip_updated=ip_updated, ok=request.args.get("ok"))


@app.route("/peers")
def peers():
    stats = wg_status()
    rows = [dict(p, **peer_stats(p, stats)) for p in load_reg()["peers"] if not p.get("revoked")]
    body = """
    {% if ok %}<div class="msg">{{ ok }}</div>{% endif %}
    <div class="card"><h2>设备与对等体</h2>
    <table><tr><th>设备</th><th>使用人</th><th>IP</th><th>状态</th><th>创建时间</th><th>操作</th></tr>
    {% for r in rows %}<tr>
      <td>{{ r.label }}<div class="small">{{ r.id }}</div>
        <form method="post" action="/peer/{{ r.id }}/rename" style="margin-top:6px;display:flex;gap:4px">
          <input name="label" value="{{ r.label }}" maxlength="60" style="width:150px;padding:4px 6px;font-size:12px">
          <button class="btn gray" type="submit" style="padding:4px 8px;font-size:12px">改名</button>
        </form></td><td>{{ r.owner }}</td><td>{{ r.ip }}</td>
      <td><span class="tag {{ 'on' if r.state=='在线' else ('off' if r.state=='离线' else 'never') }}">{{ r.state }}</span></td>
      <td class="small">{{ r.created_at }}</td>
      <td>
        <a class="btn" href="/peer/{{ r.id }}/config/github">GitHub 配置</a>
        <a class="btn gray" href="/peer/{{ r.id }}/config/full">全局配置</a>
        <a class="btn gray" href="/peer/{{ r.id }}/qr/github">二维码</a>
        <form method="post" action="/peer/{{ r.id }}/toggle" style="display:inline">
          <button class="btn gray" type="submit">{{ '停用' if r.enabled else '启用' }}</button></form>
        <form method="post" action="/peer/{{ r.id }}/revoke" style="display:inline" onsubmit="return confirm('确认吊销该设备？')">
          <button class="btn red" type="submit">吊销</button></form>
      </td></tr>{% endfor %}</table></div>
    <div class="card"><h2>新增设备</h2>
    <form method="post" action="/peers/add" style="max-width:420px">
      <label>设备名称</label><input name="label" placeholder="例如：Windows 11 办公本" required>
      <label>使用人</label><input name="owner" placeholder="例如：zhangsan" value="admin" required>
      <button class="btn" type="submit">生成并添加</button>
    </form>
    <p class="small">每次添加都会生成独立密钥对，并写入审计日志。</p></div>
    """
    return page(body, active="peers", rows=rows, ok=request.args.get("ok"))


@app.route("/peers/add", methods=["POST"])
def add_peer():
    reg = load_reg()
    used = {int(p["ip"].split(".")[-1]) for p in reg["peers"]}
    nxt = 2
    while nxt in used:
        nxt += 1
    pid = "p" + datetime.datetime.now().strftime("%Y%m%d%H%M%S")
    label = request.form.get("label", "").strip()[:60] or "未命名设备"
    owner = request.form.get("owner", "").strip()[:40] or "unknown"
    priv = subprocess.check_output(["wg", "genkey"], text=True).strip()
    pub = subprocess.check_output(["wg", "pubkey"], input=priv + "\n", text=True).strip()
    peer = {
        "id": pid, "label": label, "owner": owner,
        "ip": f"10.9.0.{nxt}", "private_key": priv, "public_key": pub,
        "created_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "enabled": True, "revoked": False,
    }
    reg["peers"].append(peer)
    save_reg(reg)
    vpnctl("rebuild")
    audit("peer_created", actor="admin", ip=client_ip(),
          target=pid, detail=f"label={label} owner={owner} ip={peer['ip']}")
    return redirect(url_for("peers", ok=f"已添加设备 {label}"))


@app.route("/peer/<pid>/rename", methods=["POST"])
def rename_peer(pid):
    label = request.form.get("label", "").strip()[:60] or "未命名设备"
    reg = load_reg()
    old = None
    for p in reg["peers"]:
        if p["id"] == pid:
            old = p.get("label", "")
            p["label"] = label
            break
    if old is None:
        return "not found", 404
    save_reg(reg)
    vpnctl("rebuild")
    audit("peer_renamed", actor="admin", ip=client_ip(), target=pid,
          detail=f"from={old} to={label}")
    return redirect(url_for("peers", ok=f"设备已重命名为 {label}"))


@app.route("/github-ips/refresh", methods=["POST"])
def refresh_github_ips():
    try:
        vpnctl("refresh-ips")
        audit("github_ips_refreshed", actor="admin", ip=client_ip())
        msg = "GitHub IP 库已更新"
    except Exception as exc:
        audit("github_ips_refresh_failed", actor="admin", ip=client_ip(), detail=str(exc)[:200])
        msg = "更新失败，请查看审计日志"
    return redirect(url_for("dashboard", ok=msg))


@app.route("/peer/<pid>/revoke", methods=["POST"])
def revoke_peer(pid):
    reg = load_reg()
    for p in reg["peers"]:
        if p["id"] == pid:
            p["revoked"] = True
            p["enabled"] = False
            break
    save_reg(reg)
    vpnctl("rebuild")
    audit("peer_revoked", actor="admin", ip=client_ip(), target=pid)
    return redirect(url_for("peers", ok=f"已吊销设备 {pid}"))


@app.route("/peer/<pid>/toggle", methods=["POST"])
def toggle_peer(pid):
    reg = load_reg()
    for p in reg["peers"]:
        if p["id"] == pid:
            p["enabled"] = not p.get("enabled", True)
            audit("peer_enabled" if p["enabled"] else "peer_disabled",
                  actor="admin", ip=client_ip(), target=pid)
            break
    save_reg(reg)
    vpnctl("rebuild")
    return redirect(url_for("peers", ok="设备状态已更新"))


@app.route("/peer/<pid>/config/<mode>")
def download_config(pid, mode):
    if mode not in ("full", "github"):
        return "invalid mode", 400
    peer = next((p for p in load_reg()["peers"] if p["id"] == pid), None)
    if not peer:
        return "not found", 404
    text = build_conf(peer, mode)
    audit("config_downloaded", actor="admin", ip=client_ip(),
          target=pid, detail=f"mode={mode}")
    return Response(text, mimetype="text/plain; charset=utf-8",
                    headers={"Content-Disposition": f'attachment; filename="{pid}-{mode}.conf"'})


@app.route("/peer/<pid>/qr/<mode>")
def qr_code(pid, mode):
    if mode not in ("full", "github"):
        return "invalid mode", 400
    peer = next((p for p in load_reg()["peers"] if p["id"] == pid), None)
    if not peer:
        return "not found", 404
    qr = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L,
                       box_size=8, border=2)
    qr.add_data(build_conf(peer, mode))
    qr.make(fit=True)
    img = qr.make_image(fill_color="black", back_color="white")
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    buf.seek(0)
    audit("qr_generated", actor="admin", ip=client_ip(),
          target=pid, detail=f"mode={mode}")
    return send_file(buf, mimetype="image/png")


@app.route("/audit")
def audit_page():
    hours = int(request.args.get("hours", 24))
    event_filter = request.args.get("event", "").strip()
    cutoff = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=hours)).isoformat()
    rows = []
    try:
        for line in open(AUDIT_LOG, encoding="utf-8"):
            if not line.strip():
                continue
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if r.get("ts", "") >= cutoff and (not event_filter or event_filter in r.get("event", "")):
                rows.append(r)
    except FileNotFoundError:
        pass
    rows = rows[-500:]
    body = """
    <div class="card"><h2>安全审计日志</h2>
    <form method="get" style="margin-bottom:14px">
      <label>时间范围</label>
      <select name="hours"><option value="1" {{ 'selected' if hours==1 }}>1 小时</option>
      <option value="24" {{ 'selected' if hours==24 }}>24 小时</option>
      <option value="168" {{ 'selected' if hours==168 }}>7 天</option>
      <option value="720" {{ 'selected' if hours==720 }}>30 天</option></select>
      <label>事件类型</label><input name="event" value="{{ event_filter }}" placeholder="如 admin_login / peer_created">
      <button class="btn" type="submit" style="margin-left:10px">筛选</button>
      <a class="btn gray" href="/audit/export">导出 JSONL</a>
    </form>
    <p class="small">共 {{ rows|length }} 条记录（最多显示 500 条）。连接状态每 5 分钟采集一次；管理员操作实时记录。</p>
    <table><tr><th>时间</th><th>事件</th><th>操作者</th><th>对象</th><th>来源 IP</th><th>详情</th></tr>
    {% for r in rows %}<tr><td class="small">{{ r.ts }}</td><td>{{ r.event }}</td>
      <td>{{ r.get('actor','-') }}</td><td>{{ r.get('peer_id') or r.get('target','-') }}</td>
      <td class="small">{{ r.get('endpoint') or r.get('ip','-') }}</td>
      <td class="small">{{ r.get('detail') or r.get('state','-') }}
      {% if r.event=='peer_status' %} ↓{{ '%.1f'|format(r.get('rx_bytes',0)/1048576) }}MB ↑{{ '%.1f'|format(r.get('tx_bytes',0)/1048576) }}MB{% endif %}</td></tr>
    {% endfor %}</table></div>
    """
    return page(body, active="audit", rows=rows, hours=hours, event_filter=event_filter)


@app.route("/audit/export")
def audit_export():
    audit("audit_exported", actor="admin", ip=client_ip())
    data = open(AUDIT_LOG, "rb").read()
    return Response(data, mimetype="application/json",
                    headers={"Content-Disposition": 'attachment; filename="vpn-audit.jsonl"'})


@app.route("/password", methods=["GET", "POST"])
def password():
    msg = None
    if request.method == "POST":
        old = request.form.get("old", "")
        new = request.form.get("new", "")
        if not verify_pw(old, config["password_hash"]):
            msg = "原密码错误"
        elif len(new) < 10:
            msg = "新密码至少 10 位"
        else:
            config["password_hash"] = hash_pw(new)
            with open(CONFIG_PATH, "w", encoding="utf-8") as fh:
                json.dump(config, fh, ensure_ascii=False, indent=2)
            audit("admin_password_changed", actor="admin", ip=client_ip())
            msg = "密码已更新"
    body = """
    <div class="card" style="max-width:420px"><h2>修改管理员密码</h2>
    {% if msg %}<div class="msg">{{ msg }}</div>{% endif %}
    <form method="post"><label>当前密码</label><input type="password" name="old" required>
    <label>新密码（至少 10 位）</label><input type="password" name="new" minlength="10" required>
    <button class="btn" type="submit" style="margin-top:14px">更新</button></form></div>
    """
    return page(body, active="pwd", msg=msg)


if __name__ == "__main__":
    from waitress import serve
    serve(app, host="127.0.0.1", port=8080, threads=8)
