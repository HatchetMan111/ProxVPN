"""ProxVPN Gateway Web UI backend (FastAPI).

Endpoints:
  GET  /api/status      tunnel up/down, kill switch, handshake, transfer
  POST /api/connect     wg-quick up proton (idempotent)
  POST /api/disconnect  wg-quick down proton (idempotent)
  POST /api/test        connectivity test through the tunnel (proxy proof)
  POST /api/config      save pasted ProtonVPN WireGuard config
  GET  /api/logs        last service log lines
  GET  /api/health      lightweight liveness probe
  POST /api/login       exchange password for a session token
  POST /api/logout      drop the current session token

Everything runs locally; no cloud services required.

Auth: when PROXVPN_AUTH_FILE (default /etc/proxvpn/auth.json) exists, every
/api/* route except /api/health and /api/login requires a session token
(Authorization: Bearer <token> or X-ProxVPN-Token). Without the file the UI
stays open (the installer always writes the file and prints the password once).
"""
from __future__ import annotations

import base64
import hmac
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import time
from pathlib import Path

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles

app = FastAPI(title="ProxVPN Gateway", docs_url=None, redoc_url=None)

WG_IF = "proton"  # matches /etc/wireguard/proton.conf
WG_CONF = Path(os.environ.get("PROXVPN_WG_CONF", "/etc/wireguard/proton.conf"))
WG_QUICK = shutil.which("wg-quick") or "wg-quick"
STATIC_DIR = Path(__file__).parent / "static"
AUTH_FILE = Path(os.environ.get("PROXVPN_AUTH_FILE", "/etc/proxvpn/auth.json"))

WEB_PORT = int(os.environ.get("PROXVPN_WEB_PORT", "8090"))
TOKEN_TTL = 12 * 3600  # seconds a session token stays valid

SETTINGS_FILE = Path(os.environ.get("PROXVPN_SETTINGS_FILE", "/etc/proxvpn/settings.json"))
LAN2_FILE = Path(os.environ.get("PROXVPN_LAN2_FILE", "/etc/proxvpn/lan2.json"))
NFT_CONF = Path(os.environ.get("PROXVPN_NFT_CONF", "/etc/nftables.conf"))
WATCHDOG_TIMER = "proxvpn-watchdog.timer"
SETTINGS_DEFAULTS = {
    "killswitch": True,      # forward policy drop unless traffic goes via the tunnel
    "dns_servers": [],       # LAN DNS (AdGuard / Pi-hole) allowed directly, not via tunnel
    "allow_cidr": "",        # only this subnet may use the gateway ('' = every client)
    "watchdog": True,        # auto-reconnect the tunnel when the handshake goes stale
}

# API paths reachable without a token: liveness probe, pre-login auth probe,
# and login itself (needed to obtain a token)
_OPEN_PATHS = {"/api/health", "/api/auth", "/api/login"}


def _run(cmd: list[str], timeout: int = 20) -> tuple[int, str, str]:
    """Run command, return (returncode, stdout, stderr). Never raises."""
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip()
    except subprocess.TimeoutExpired as e:
        out = e.stdout if isinstance(e.stdout, str) else ""
        return 124, out, f"timeout after {timeout}s: {' '.join(cmd)}"
    except FileNotFoundError:
        return 127, "", f"command not found: {cmd[0]}"


def _full_chain(rc: int, out: str, err: str, cmd: list[str]) -> dict:
    """Return the complete error chain, never just the last line."""
    return {
        "command": " ".join(cmd),
        "exit_code": rc,
        "stdout": out,
        "stderr": err,
    }


# --------------------------- auth ---------------------------
def _load_auth() -> dict:
    try:
        return json.loads(AUTH_FILE.read_text())
    except (OSError, ValueError):
        return {}


def _tokens() -> dict:
    """Valid, unexpired session tokens: {token: expiry}."""
    now = time.time()
    raw = _load_auth().get("tokens", {})
    return {t: e for t, e in raw.items() if isinstance(e, (int, float)) and e > now}


def _auth_enabled() -> bool:
    return AUTH_FILE.exists()


def _check_auth(request: Request) -> None:
    if not _auth_enabled():
        return
    path = request.url.path
    if not path.startswith("/api/"):
        return  # the SPA (/, /assets) stays public - otherwise no login screen
    if path in _OPEN_PATHS:
        return
    header = request.headers.get("authorization", "")
    token = header[7:].strip() if header.lower().startswith("bearer ") else ""
    token = token or request.headers.get("x-proxvpn-token", "").strip()
    if not token or token not in _tokens():
        raise HTTPException(401, "Unauthorized. Login with the gateway password first.")


@app.middleware("http")
async def _auth_middleware(request: Request, call_next):
    try:
        _check_auth(request)
    except HTTPException as e:
        # FastAPI's HTTPException is not an ExceptionGroup, but the
        # BaseHTTPMiddleware stack of some Starlette versions wraps it.
        return JSONResponse(status_code=e.status_code, content={"detail": e.detail})
    return await call_next(request)


@app.post("/api/login")
def login(body: dict):
    if not _auth_enabled():
        return {"ok": True, "token": None, "auth_enabled": False}
    pw = str(body.get("password", ""))
    expected = str(_load_auth().get("password", ""))
    if not expected or not hmac.compare_digest(pw, expected):
        time.sleep(1.0)  # crude brute-force brake (LAN service, no lockout infra)
        raise HTTPException(401, "Wrong password.")
    token = secrets.token_urlsafe(32)
    auth = _load_auth()
    tokens = auth.setdefault("tokens", {})
    now = time.time()
    for t in [k for k, e in tokens.items() if not isinstance(e, (int, float)) or e <= now]:
        tokens.pop(t, None)  # prune expired entries instead of growing forever
    tokens[token] = now + TOKEN_TTL
    _save_auth(auth)
    return {"ok": True, "token": token, "expires_in": TOKEN_TTL, "auth_enabled": True}


def _save_auth(auth: dict) -> None:
    AUTH_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = AUTH_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(auth))
    tmp.chmod(0o600)
    tmp.replace(AUTH_FILE)


@app.post("/api/logout")
def logout(request: Request):
    header = request.headers.get("authorization", "")
    token = header[7:].strip() if header.lower().startswith("bearer ") else ""
    token = token or request.headers.get("x-proxvpn-token", "").strip()
    if token:
        auth = _load_auth()
        auth.get("tokens", {}).pop(token, None)
        _save_auth(auth)
    return {"ok": True}


@app.get("/api/auth")
def auth_state():
    """Whether a login is required (the UI calls this before anything else)."""
    return {"auth_enabled": _auth_enabled()}


# --------------------------- settings + firewall engine ---------------------------
# /etc/proxvpn/settings.json is the single source of truth for the nftables
# kill switch. Both the installer (python main.py regen) and the Web UI
# (POST /api/settings) regenerate /etc/nftables.conf from it, so they can
# never drift apart.
def _settings() -> dict:
    try:
        data = json.loads(SETTINGS_FILE.read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _merged_settings() -> dict:
    st = dict(SETTINGS_DEFAULTS)
    st.update({k: v for k, v in _settings().items() if k in SETTINGS_DEFAULTS})
    return st


def _save_settings(st: dict) -> None:
    SETTINGS_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = SETTINGS_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(st, indent=2))
    tmp.chmod(0o600)
    tmp.replace(SETTINGS_FILE)


def _norm_dns_servers(raw) -> tuple[list[str], list[str]]:
    """Split input into normalized IPs and rejected entries (with reason)."""
    ok, bad = [], []
    if isinstance(raw, str):
        raw = [x for x in raw.replace(";", ",").split(",")]
    for item in raw or []:
        entry = str(item).strip()
        if not entry:
            continue
        try:
            ok.append(str(ipaddress.ip_address(entry)))
        except ValueError:
            bad.append(f"{entry}: not an IP address (AdGuard/Pi-hole are given as IP)")
    return ok, bad


def _validate_cidr(raw: str) -> str:
    cidr = str(raw or "").strip()
    if not cidr:
        return ""
    return str(ipaddress.ip_network(cidr, strict=False))  # raises ValueError -> 400


def _lan2_config() -> dict | None:
    """Optional dedicated VPN-LAN (Variante B): second CT interface + DHCP.

    Installed by VPN_LAN=1 into /etc/proxvpn/lan2.json. Returns normalized
    config or None when disabled/absent/invalid."""
    try:
        data = json.loads(LAN2_FILE.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or not data.get("enabled", False):
        return None
    iface = str(data.get("interface") or "eth1").strip()
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", iface):
        return None
    try:
        cidr = ipaddress.ip_network(str(data.get("cidr") or "").strip(), strict=False)
    except ValueError:
        return None
    if cidr.version != 4:
        return None
    gateway = str(data.get("gateway") or "").strip()
    try:
        if ipaddress.ip_address(gateway) not in cidr:
            return None
    except ValueError:
        return None
    dns: list[str] = []
    for item in data.get("dns", []) or []:
        try:
            parsed = ipaddress.ip_address(str(item).strip())
        except ValueError:
            continue
        if parsed.version == 4:
            dns.append(str(parsed))
    return {
        "enabled": True,
        "interface": iface,
        "cidr": str(cidr),
        "gateway": gateway,
        "dns": dns,
        "bridge": str(data.get("bridge") or ""),
        "dhcp_start": str(data.get("dhcp_start") or ""),
        "dhcp_end": str(data.get("dhcp_end") or ""),
    }


def _render_nftables(st: dict) -> str:
    """Render the complete nftables.conf (IPv4 + IPv6) from settings."""
    ks = bool(st.get("killswitch", True))
    cidr_raw = _validate_cidr(st.get("allow_cidr", ""))
    cidr = ipaddress.ip_network(cidr_raw, strict=False) if cidr_raw else None
    dns, _bad = _norm_dns_servers(st.get("dns_servers", []))
    lan2 = _lan2_config()
    policy = "drop" if ks else "accept"
    # nft needs the matching family keyword: "ip6 saddr" for IPv6, "ip" for IPv4
    src = f"{'ip6' if cidr and cidr.version == 6 else 'ip'} saddr {cidr} " if cidr else ""

    fwd = [
        "    ct state established,related accept",
        f'    iifname "eth0" {src}oifname "{WG_IF}" counter accept comment "tunnel_fwd"',
        f'    iifname "{WG_IF}" oifname "eth0" counter accept comment "tunnel_rev"',
    ]
    input_extra = ""
    if lan2:
        l_if = lan2["interface"]
        # Dedicated VPN-LAN: clients may only enter the tunnel (NAT is done
        # in postrouting). Explicit isolation drops keep LAN1/Proxmox and
        # LAN2 separate even while the kill switch is toggled off, and the
        # Web-UI stays reachable on LAN1 only.
        fwd.append(f'    iifname "{l_if}" oifname "eth0" counter drop comment "lan2_isolation"')
        fwd.append(f'    iifname "eth0" oifname "{l_if}" counter drop comment "lan2_isolation"')
        fwd.append(f'    iifname "{l_if}" ip saddr {lan2["cidr"]} oifname "{WG_IF}" counter accept comment "tunnel_fwd"')
        fwd.append(f'    iifname "{WG_IF}" oifname "{l_if}" counter accept comment "tunnel_rev"')
        input_extra = f'    iifname "{l_if}" tcp dport {WEB_PORT} drop comment "lan2_mgmt"\n'
    for ip in dns:  # LAN DNS answers directly, never squeezed through the tunnel
        fam = "ip6" if ipaddress.ip_address(ip).version == 6 else "ip"
        fwd.append(f'    {fam} daddr {ip} udp dport 53 counter accept comment "dns"')
        fwd.append(f'    {fam} daddr {ip} tcp dport 53 counter accept comment "dns"')

    v6_table = ""
    if os.environ.get("PROXVPN_NO_IPV6", "0") != "1":
        # Must be family "ip6" (NOT "inet"): an inet table with an empty
        # forward chain policy drop also matches IPv4 and silently drops ALL
        # forwarded LAN client traffic. table inet proxvpn above already
        # handles IPv4 (and IPv6 accepts); proxvpn6 only blocks IPv6 when the
        # kill switch is on.
        v6_table = f"""
table ip6 proxvpn6 {{
  chain forward {{
    type filter hook forward priority 0; policy {policy};
  }}
  chain postrouting {{
    type nat hook postrouting priority 100;
    oifname "{WG_IF}" masquerade
  }}
}}
"""

    return f"""#!/usr/sbin/nft -f

# Replace only the ProxVPN tables. A global "flush ruleset" would also wipe
# wg-quick-proton (preraw/premangle/postmangle) and any foreign tables on
# every settings change.
table inet proxvpn
delete table inet proxvpn
table inet proxvpn6
delete table inet proxvpn6
table ip6 proxvpn6
delete table ip6 proxvpn6

table inet proxvpn {{
  chain input {{
    type filter hook input priority 0; policy accept;
{input_extra}    tcp dport {WEB_PORT} accept
  }}
  chain forward {{
    type filter hook forward priority 0; policy {policy};
{chr(10).join(fwd)}
  }}
  chain postrouting {{
    type nat hook postrouting priority 100;
    oifname "{WG_IF}" masquerade
  }}
}}
{v6_table}"""


def regen_firewall() -> dict:
    """Write nftables.conf from settings and apply it. Never raises."""
    st = _merged_settings()
    try:
        text = _render_nftables(st)
    except ValueError as e:
        return {"ok": False, "error": f"invalid setting: {e}"}
    previous = NFT_CONF.read_text() if NFT_CONF.exists() else None
    try:
        NFT_CONF.parent.mkdir(parents=True, exist_ok=True)
        NFT_CONF.write_text(text)
    except OSError as e:
        return {"ok": False, "error": f"cannot write {NFT_CONF}: {e}"}
    rc, out, err = _run(["nft", "-f", str(NFT_CONF)])
    if rc != 0 and previous is not None:
        NFT_CONF.write_text(previous)  # leave the box in its previous state
        _run(["nft", "-f", str(NFT_CONF)])
        return {"ok": False, "error": f"nft -f failed: {err or out}", **_full_chain(rc, out, err, ["nft", "-f", str(NFT_CONF)])}
    _run(["bash", "-c", "sysctl -q -w net.ipv4.ip_forward=1"])
    return {"ok": rc == 0, "error": None if rc == 0 else (err or out)}


def _set_watchdog(enabled: bool) -> None:
    cmd = ["systemctl", "enable", "--now", WATCHDOG_TIMER] if enabled else ["systemctl", "disable", "--now", WATCHDOG_TIMER]
    _run(cmd)


# --------------------------- status helpers ---------------------------
def _killswitch_active() -> bool:
    rc, out, _ = _run(["nft", "list", "chain", "inet", "proxvpn", "forward"])
    if rc != 0 or "policy drop" not in out:
        return False
    return WG_IF in out


def _lan_ip() -> str | None:
    rc, out, _ = _run(["ip", "-4", "-o", "addr", "show", "dev", "eth0"])
    if rc != 0:
        return None
    match = re.search(r"inet ([0-9.]+)", out)
    return match.group(1) if match else None


def _wg_status() -> dict:
    show_rc, show_out, show_err = _run(["wg", "show", WG_IF])
    up = show_rc == 0 and bool(show_out)
    endpoint = None
    handshake = None
    transfer = None
    in_peer = False
    for line in show_out.splitlines():
        stripped = line.strip()
        if stripped.startswith("peer:"):
            in_peer = True
        # only trust the first peer block (wg show <if> may list several)
        if in_peer and endpoint is None and stripped.startswith("endpoint:"):
            endpoint = stripped.split(":", 1)[1].strip()
        elif in_peer and handshake is None and stripped.startswith("latest handshake:"):
            handshake = stripped.split(":", 1)[1].strip()
        elif in_peer and transfer is None and stripped.startswith("transfer:"):
            transfer = stripped.split(":", 1)[1].strip()
    try:
        configured = WG_CONF.stat().st_size > 0
    except OSError:  # missing or unreadable /etc/wireguard
        configured = False
    return {
        "configured": configured,
        "up": up,
        "endpoint": endpoint,
        "latest_handshake": handshake,
        "transfer": transfer,
        "killswitch_active": _killswitch_active(),
        "gateway_ip": _lan_ip(),
        "killswitch_iface": WG_IF,
        "auth_enabled": _auth_enabled(),
        "detail": show_err if show_rc != 0 and "No such device" not in show_err else "",
    }


# --------------------------- routes ---------------------------
@app.get("/api/status")
def status():
    st = _wg_status()
    st["web_port"] = WEB_PORT
    st["lan2"] = _lan2_config()
    return st


@app.get("/api/health")
def health():
    return {"ok": True}


def _wg_up() -> tuple[int, str, str]:
    return _run([WG_QUICK, "up", WG_IF], timeout=45)


def _wg_down() -> tuple[int, str, str]:
    return _run([WG_QUICK, "down", WG_IF], timeout=45)


@app.post("/api/connect")
def connect():
    try:
        has_conf = WG_CONF.stat().st_size > 0
    except OSError:
        has_conf = False
    if not has_conf:
        raise HTTPException(400, "No WireGuard config found. Use 'Setup' in the Web UI first.")
    if _wg_status()["up"]:
        return {"ok": True, "already_up": True, **_wg_status()}
    rc, out, err = _wg_up()
    if rc != 0:
        return JSONResponse(
            status_code=500,
            content={
                "error": "wg-quick up failed",
                **_full_chain(rc, out, err, [WG_QUICK, "up", WG_IF]),
                "wg_show": _wg_status(),
            },
        )
    return {"ok": True, **_wg_status()}


@app.post("/api/disconnect")
def disconnect():
    if not _wg_status()["up"]:
        return {"ok": True, "already_down": True, **_wg_status()}
    rc, out, err = _wg_down()
    if rc != 0:
        return JSONResponse(
            status_code=500,
            content={
                "error": "wg-quick down failed",
                **_full_chain(rc, out, err, [WG_QUICK, "down", WG_IF]),
            },
        )
    return {"ok": True, **_wg_status()}


@app.post("/api/test")
def test():
    """Prove that traffic really leaves through the tunnel.

    Strategy (no external dependency on a single service):
      1. Ask ipify through the tunnel interface (bound via --interface).
      2. If that fails, ask ifconfig.me / icanhazip.com through the tunnel.
      3. If the tunnel is down, report that honestly and show the direct IP
         (which the kill switch does not block for the host itself).
    The answer is trustworthy because curl is bound to the WireGuard
    interface, so a success can only come through the tunnel.
    """
    st = _wg_status()
    probes = []
    if st["up"]:
        for url in ("https://api.ipify.org", "https://ifconfig.me/ip", "https://icanhazip.com"):
            rc, out, err = _run(
                ["curl", "-fsS", "-m", "8", "--interface", WG_IF, url], timeout=12
            )
            probes.append({"url": url, "ok": rc == 0, "ip": out if rc == 0 else None,
                           "error": None if rc == 0 else (err or f"exit {rc}")})
            if rc == 0:
                break
        via_tunnel = next((p["ip"] for p in probes if p["ok"]), None)
    else:
        via_tunnel = None
    # Bind the "direct" request to eth0 as well: with the tunnel up, an
    # unbound curl uses the tunnel policy route and would report the tunnel
    # IP as the direct one.
    rc, direct, err = _run(["curl", "-fsS", "-m", "8", "--interface", "eth0", "https://api.ipify.org"], timeout=12)
    dns_failed = bool(probes) and all(
        "resolv" in (p.get("error") or "").lower() or "resolve" in (p.get("error") or "").lower()
        for p in probes
    )
    if via_tunnel:
        verdict = "traffic leaves through the tunnel"
    elif dns_failed:
        verdict = "DNS resolution failed - system /etc/resolv.conf is unreachable (tunnel handshake may be fine)"
    else:
        verdict = "no answer through the tunnel - tunnel down or peer unreachable"
    return {
        "tunnel_up": st["up"],
        "killswitch_active": st["killswitch_active"],
        "public": {
            "reachable": bool(via_tunnel),
            "ip": via_tunnel,
            "via": "tunnel" if via_tunnel else None,
            "probes": probes,
            "direct_ip": direct if rc == 0 else None,
            "direct_error": None if rc == 0 else (err or f"exit {rc}"),
        },
        "verdict": verdict,
    }


def _has_global_ipv6() -> bool:
    rc, out, _err = _run(["ip", "-6", "-o", "addr", "show", "scope", "global"])
    return rc == 0 and bool(out.strip())


def _sanitize_ipv6_entries(conf: str) -> tuple[str, str | None]:
    """Proton configs ship IPv6 entries in Address/DNS (2a07:b944::...) and
    ::/0 in AllowedIPs. On IPv4-only containers wg-quick up dies trying to
    configure them ('rtnetlink: Cannot add'), so drop every IPv6 entry from
    Address/DNS/AllowedIPs when the container has no global IPv6 address.
    Returns (config, note-or-None)."""
    if _has_global_ipv6():
        return conf, None
    out_lines: list[str] = []
    adjusted_keys: list[str] = []
    for line in conf.splitlines():
        m = re.match(r"^(\s*(Address|DNS|AllowedIPs)\s*=\s*)(.+)$", line)
        if m and ":" in m.group(3):
            entries = [e.strip() for e in m.group(3).split(",")]
            kept = [e for e in entries if ":" not in e]
            if kept and len(kept) != len(entries):
                out_lines.append(m.group(1) + ", ".join(kept))
                adjusted_keys.append(m.group(2))
                continue
        out_lines.append(line)
    if not adjusted_keys:
        return conf, None
    note = ("IPv6-Einträge aus " + ", ".join(adjusted_keys) +
            " entfernt, weil der Container keine globale IPv6-Adresse hat (IPv4-only-LAN).")
    return "\n".join(out_lines), note


def _ensure_mtu(conf: str) -> tuple[str, str | None]:
    """Proton configs usually omit MTU; wg-quick then picks 1420. On paths
    with a lower outer MTU (common for LXC behind PPPoE/VPN/NAT) large TLS
    packets blackhole: handshake, ping and DNS work, HTTPS hangs. 1280 is the
    IPv4/IPv6 minimum MTU and works everywhere; an explicit MTU is kept."""
    if re.search(r"^\s*MTU\s*=", conf, re.MULTILINE | re.IGNORECASE):
        return conf, None
    out: list[str] = []
    inserted = False
    for line in conf.splitlines():
        out.append(line)
        if not inserted and re.match(r"^\s*\[Interface\]\s*$", line, re.IGNORECASE):
            out.append("MTU = 1280")
            inserted = True
    if not inserted:
        return conf, None
    note = "MTU = 1280 ergänzt (Config ohne MTU; verhindert Timeouts großer TLS-Pakete auf Strecken mit kleinerem Path-MTU)."
    return "\n".join(out), note


_WG_KNOWN_KEYS = {
    "privatekey", "address", "dns", "listenport", "mtu", "table",
    "preup", "postup", "predown", "postdown", "saveconfig",
    "publickey", "presharedkey", "allowedips", "endpoint", "persistentkeepalive",
}


def _clean_and_validate_config(conf: str) -> tuple[str | None, str]:
    """Fallback when 'wg-quick strip' rejects a config: keep only real
    WireGuard lines (sections + known keys + comments) and validate the
    essentials ourselves (32-byte base64 keys, endpoint present).
    Returns (cleaned_config | None, problems)."""
    kept: list[str] = []
    section = None
    iface: dict[str, list[str]] = {}
    peer: dict[str, list[str]] = {}
    for line in conf.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped.startswith(";"):
            kept.append(line)
            continue
        m = re.match(r"^\[(Interface|Peer)\]\s*(?:[#;].*)?$", stripped)
        if m:
            section = m.group(1).lower()
            kept.append(line)
            continue
        m = re.match(r"^([A-Za-z]+)\s*=\s*(.+)$", stripped)
        if m and section and m.group(1).lower() in _WG_KNOWN_KEYS:
            kept.append(line)
            target = iface if section == "interface" else peer
            target.setdefault(m.group(1).lower(), []).append(m.group(2).strip())

    def _valid_key(values: list[str]) -> bool:
        for v in values:
            try:
                if len(base64.b64decode(v, validate=True)) == 32:
                    return True
            except Exception:
                continue
        return False

    problems = []
    if not _valid_key(iface.get("privatekey", [])):
        problems.append("PrivateKey fehlt oder ist kein gültiger 32-Byte-Schlüssel (komplette [Interface]-Sektion einfügen?)")
    if not _valid_key(peer.get("publickey", [])):
        problems.append("PublicKey fehlt oder ist ungültig ([Peer]-Sektion vorhanden?)")
    if not peer.get("endpoint"):
        problems.append("Endpoint fehlt in [Peer]")
    if problems:
        return None, "; ".join(problems)
    return "\n".join(kept).strip(), ""


@app.post("/api/config")
def save_config(body: dict):
    raw = body.get("config", "")
    # Proton .conf files copied on Windows often carry CRLF endings and/or a
    # BOM - wg-quick strip rejects keys with a trailing \r, which made the
    # save fail although the pasted config was perfectly fine.
    conf = ("" if raw is None else str(raw))
    conf = conf.replace("\r\n", "\n").replace("\r", "\n").lstrip("\ufeff").strip()
    if not conf or "[Interface]" not in conf or "[Peer]" not in conf:
        raise HTTPException(400, "Config does not look like a WireGuard config ([Interface]/[Peer] missing).")
    # Users copy the Proton config together with surrounding text (mail,
    # chat, instructions) - only the block starting at [Interface] is config.
    conf = conf[conf.index("[Interface]"):].strip()
    if "privatekey" not in conf.lower():
        raise HTTPException(400, "Config has no PrivateKey.")
    conf, config_adjusted = _sanitize_ipv6_entries(conf)
    conf, mtu_note = _ensure_mtu(conf)
    if mtu_note:
        config_adjusted = "; ".join(x for x in (config_adjusted, mtu_note) if x)
    try:
        previous = WG_CONF.read_text() if WG_CONF.exists() and WG_CONF.stat().st_size > 0 else None
    except OSError:
        previous = None
    was_up = _wg_status()["up"]
    strip_warning = None
    try:
        WG_CONF.parent.mkdir(parents=True, exist_ok=True)
        WG_CONF.write_text(conf + "\n")
        WG_CONF.chmod(0o600)
        rc, out, err = _run([WG_QUICK, "strip", str(WG_CONF)])
        if rc != 0:
            # wg-quick strip is strict (and occasionally quirky in minimal
            # containers). If our own parser accepts the config, save the
            # cleaned version and let the tunnel start be the judge.
            cleaned, problem = _clean_and_validate_config(conf)
            if cleaned:
                WG_CONF.write_text(cleaned + "\n")
                WG_CONF.chmod(0o600)
                conf = cleaned
                strip_warning = err
            elif previous:
                # never destroy a working config because of a typo in the new one
                WG_CONF.write_text(previous)
                WG_CONF.chmod(0o600)
                raise HTTPException(400, f"wg-quick rejected the config (previous config restored): {err} | Eigene Prüfung: {problem}")
            else:
                WG_CONF.unlink(missing_ok=True)
                raise HTTPException(400, f"wg-quick rejected the config: {err} | Eigene Prüfung: {problem}")
        # Auto-reconnect after reboot (idempotent; harmless without tunnel up)
        _run(["systemctl", "enable", f"wg-quick@{WG_IF}"])
    except PermissionError as e:
        raise HTTPException(500, f"Cannot write {WG_CONF}: {e}")
    # Bring the tunnel up with the just-saved config right away: saving the
    # config used to leave a down tunnel down (only enabled for the next
    # boot), and users saw 'disconnected' with a valid config in place.
    restarted = False
    started = False
    tunnel_error = None
    if was_up:
        # the running interface still uses the old config - bounce it so the
        # UI state matches what is actually saved
        _wg_down()
        rc, out, err = _wg_up()
        if rc != 0:
            # NOTE: the config IS saved - report it as tunnel_error (200),
            # not as a rejection; a 500 here made the UI claim the config
            # was refused although it was written to disk.
            tunnel_error = {
                **_full_chain(rc, out, err, [WG_QUICK, "up", WG_IF]),
                "hint": "Config ist gespeichert, aber der Neustart des Tunnels ist fehlgeschlagen. Run Diagnose in the UI.",
            }
        else:
            restarted = True
    else:
        rc, out, err = _wg_up()
        if rc != 0:
            tunnel_error = {
                **_full_chain(rc, out, err, [WG_QUICK, "up", WG_IF]),
                "hint": "Config is saved. Run the Diagnose button in the UI - it checks TUN device, endpoint DNS and the wg-quick log.",
            }
        else:
            started = True
    return {"ok": True, "saved": str(WG_CONF), "auto_reconnect": True,
            "tunnel_restarted": restarted, "tunnel_started": started,
            "tunnel_error": tunnel_error, "config_adjusted": config_adjusted,
            "strip_warning": strip_warning}


@app.get("/api/settings")
def get_settings():
    return _merged_settings()


@app.post("/api/settings")
def set_settings(body: dict):
    st = _merged_settings()
    errors = []

    if "killswitch" in body:
        st["killswitch"] = bool(body["killswitch"])

    if "watchdog" in body:
        st["watchdog"] = bool(body["watchdog"])

    if "dns_servers" in body:
        dns, bad = _norm_dns_servers(body["dns_servers"])
        if bad:
            errors.extend(bad)
        st["dns_servers"] = dns

    if "allow_cidr" in body:
        try:
            st["allow_cidr"] = _validate_cidr(body["allow_cidr"])
        except ValueError as e:
            errors.append(f"allow_cidr: {e}")

    if errors:
        raise HTTPException(400, "; ".join(errors))

    try:
        previous_raw = SETTINGS_FILE.read_text() if SETTINGS_FILE.exists() else None
    except OSError:
        previous_raw = None
    _save_settings(st)
    fw = regen_firewall()
    if not fw["ok"]:
        # roll back: settings file must not claim a firewall that is not applied
        try:
            if previous_raw is None:
                SETTINGS_FILE.unlink(missing_ok=True)
            else:
                SETTINGS_FILE.write_text(previous_raw)
            regen_firewall()
        except OSError:
            pass
        raise HTTPException(500, f"Firewall could not be applied (previous settings restored): {fw.get('error')}")
    _set_watchdog(bool(st["watchdog"]))
    return {"ok": True, "settings": st, "firewall": fw, **_wg_status()}


@app.post("/api/dnstest")
def dnstest(body: dict | None = None):
    """TCP-connect to port 53 of every configured DNS server (reachability).

    Optional body {"servers": [...]} tests exactly those IPs (the UI sends
    its unsaved draft, so you can check an address before applying it).
    """
    servers = _merged_settings().get("dns_servers", [])
    if body and body.get("servers") is not None:
        servers, bad = _norm_dns_servers(body["servers"])
        if bad:
            raise HTTPException(400, "; ".join(bad))
    results = []
    for ip in servers:
        t0 = time.monotonic()
        try:
            with socket.create_connection((ip, 53), timeout=5):
                ok = True
                err = None
        except OSError as e:
            ok = False
            err = str(e)
        results.append({
            "server": ip,
            "ok": ok,
            "ms": round((time.monotonic() - t0) * 1000) if ok else None,
            "error": err,
        })
    return {"ok": True, "results": results,
            "hint": "Clients should use these DNS servers directly (e.g. via DHCP); the gateway lets DNS to them pass the kill switch."}


def _parse_counters(out: str) -> dict:
    stats: dict = {}
    for line in out.splitlines():
        line = line.strip()
        m = re.search(r'comment "(\w+)"', line)
        c = re.search(r"counter packets (\d+) bytes (\d+)", line)
        if not (m and c):
            continue
        name = m.group(1)
        prev = stats.get(name, {"packets": 0, "bytes": 0})
        stats[name] = {
            "packets": prev["packets"] + int(c.group(1)),
            "bytes": prev["bytes"] + int(c.group(2)),
        }
    return stats


@app.get("/api/stats")
def stats():
    """Per-rule traffic counters from the forward chain (tunnel vs. DNS)."""
    rc, out, err = _run(["nft", "list", "chain", "inet", "proxvpn", "forward"])
    if rc != 0:
        return {"ok": False, "error": err or "nft list failed", "counters": {}}
    return {"ok": True, "counters": _parse_counters(out)}


def _endpoint_from_conf() -> str | None:
    try:
        text = WG_CONF.read_text()
    except OSError:
        return None
    m = re.search(r"^Endpoint\s*=\s*(\S+)", text, re.MULTILINE | re.IGNORECASE)
    if not m:
        return None
    value = m.group(1).strip()
    if value.startswith("["):  # [ipv6]:port
        end = value.find("]")
        return value[1:end] if end > 0 else value
    return value.rsplit(":", 1)[0] if ":" in value else value


@app.post("/api/diagnose")
def diagnose():
    """Walk the whole tunnel chain and report the first weak link.

    Each check is {name, ok: true|false|null, detail}; null = not decidable
    in the current state. Plus the wg-quick journal tail and a hint that
    names the concrete next step for the first failing check.
    """
    checks: list[dict] = []

    def add(name: str, ok, detail: str) -> None:
        checks.append({"name": name, "ok": ok, "detail": detail})

    try:
        conf_size = WG_CONF.stat().st_size
    except OSError:
        conf_size = 0
    add("WireGuard-Config vorhanden", conf_size > 0,
        f"{conf_size} Bytes in {WG_CONF}" if conf_size > 0
        else "Keine Config gefunden – im Setup unten einfügen und speichern.")

    if conf_size > 0:
        rc, _out, err = _run([WG_QUICK, "strip", str(WG_CONF)])
        add("Config wird von wg-quick akzeptiert", rc == 0,
            "wg-quick strip ok" if rc == 0 else f"wg-quick strip: {err} – Syntax/Keys in der Proton-Config prüfen.")
    else:
        add("Config wird von wg-quick akzeptiert", None, "keine Config zum Prüfen")

    add("/dev/net/tun vorhanden (LXC-Gerät)", Path("/dev/net/tun").exists(),
        "TUN-Device erreichbar" if Path("/dev/net/tun").exists()
        else "FEHLT – ohne TUN kann wg-quick kein Interface erstellen. Auf dem Proxmox-Host UPDATE=1 ausführen (zieht den TUN-Passthrough nach) oder die LXC-Conf prüfen.")

    st = _wg_status()
    add("Tunnel-Interface aktiv", st["up"],
        st["endpoint"] or ("wg show proton ist leer – Interface existiert nicht." if not st["up"]
                           else "Interface aktiv, aber kein Peer in wg show proton – Config prüfen."))
    if st["up"]:
        rc, out, _err = _run(["wg", "show", WG_IF, "latest-handshakes"])
        try:
            ts = int(out.splitlines()[0].split()[-1])
            age = int(time.time() - ts) if ts > 0 else None
        except (IndexError, ValueError):
            age = None
        if age is None:
            add("Handshake frisch", False, "Noch nie ein Handshake – Endpoint/UDP prüfen (Proton-Port 51820 oder 1194?).")
        else:
            add("Handshake frisch", age < 300,
                f"Letzter Handshake vor {age} s" + ("" if age < 300 else " – Peer nicht erreichbar? Endpoint-DNS/UDP/Firewall prüfen, ggf. PersistentKeepalive = 25 in der Config."))
    else:
        add("Handshake frisch", None, "prüfbar, sobald das Interface aktiv ist")

    host = _endpoint_from_conf()
    if host:
        try:
            infos = socket.getaddrinfo(host, None, proto=socket.IPPROTO_UDP)
            ip = infos[0][4][0] if infos else "?"
            add("Endpoint auflösbar", True, f"{host} → {ip}")
        except OSError as e:
            add("Endpoint auflösbar", False, f"{host} nicht auflösbar ({e}) – die CT-DNS (vom Router per DHCP) muss Hostnamen vor dem Tunnelstart auflösen können.")
    else:
        add("Endpoint auflösbar", None, "kein Endpoint in der Config gefunden")

    rc, out, err = _run(["systemctl", "is-enabled", f"wg-quick@{WG_IF}"])
    add("Auto-Start nach Reboot aktiv", rc == 0 and out == "enabled",
        out or err or "wg-quick@proton nicht enabled")

    # wg-quick Table=auto installs a policy route (fwmark rule + table 51820),
    # so the main table keeps its eth0 default route while traffic still uses
    # the tunnel. Check the full route table, not just the main table.
    rc, routes_out, _err = _run(["ip", "-4", "route", "show", "table", "all"])
    route_lines = [line.strip() for line in routes_out.splitlines() if line.strip()]
    tunnel_default = next((line for line in route_lines
                           if line.startswith("default") and f"dev {WG_IF}" in line), None)
    add("Default-Route über Tunnel", (tunnel_default is not None) if st["up"] else None,
        tunnel_default or (route_lines[0] if route_lines else "keine Default-Route"))

    add("Kill-Switch-Firewall aktiv", st["killswitch_active"],
        "Forward-Policy: drop ohne Tunnel" if st["killswitch_active"]
        else "Forward-Policy offen – in den Firewall-Einstellungen prüfbar (gewollt, wenn Kill Switch aus).")

    lan2 = _lan2_config()
    if lan2:
        l_if = lan2["interface"]
        rc, out, _err = _run(["ip", "-4", "-o", "addr", "show", "dev", l_if])
        ok_lan2 = rc == 0 and "inet " in out
        add(f"VPN-LAN Schnittstelle {l_if} aktiv", ok_lan2,
            out.splitlines()[0] if ok_lan2 and out else f"{l_if} hat keine IPv4-Adresse – LAN2/Net1 in Proxmox prüfen.")
        rc, out, err = _run(["systemctl", "is-active", "proxvpn-dhcp.service"])
        add("VPN-LAN DHCP-Server aktiv", rc == 0 and out == "active",
            out or err or "proxvpn-dhcp.service nicht aktiv")

    rc, out, err = _run(["journalctl", "-b", "-u", f"wg-quick@{WG_IF}", "-n", "30", "--no-pager"], timeout=15)

    hint_map = [
        ("WireGuard-Config vorhanden", "Zuerst eine Proton-WireGuard-Config im Setup einfügen und speichern (ganzer Dateiinhalt inkl. [Interface] und [Peer])."),
        ("wird von wg-quick akzeptiert", "Die gespeicherte Config ist ungültig – Proton-Config neu herunterladen (UDP 1194/51820) und erneut einfügen."),
        ("/dev/net/tun", "TUN-Device fehlt im LXC: Auf dem Proxmox-Host UPDATE=1 ausführen – der Installer trägt den TUN-Passthrough in die LXC-Conf ein und startet den CT einmal neu."),
        ("Tunnel-Interface aktiv", "Interface nicht aktiv: '▶ Verbinden' drücken oder das wg-quick-Log unten lesen – dort steht die genaue Fehlermeldung von wg-quick."),
        ("Handshake frisch", "Interface da, aber kein frischer Handshake: falscher Server/Port oder UDP blockiert. Config mit anderem Proton-Server neu erzeugen (UDP 1194 statt 51820 probieren)."),
        ("Endpoint auflösbar", "CT kann den Proton-Hostnamen nicht auflösen – DNS im CT prüfen (muss vom Router per DHCP kommen, bevor der Tunnel steht)."),
        ("Auto-Start nach Reboot", "wg-quick@proton ist nicht enabled – Config einmal speichern, dann aktiviert die UI den Auto-Start."),
        ("VPN-LAN Schnittstelle", "Die zweite Schnittstelle (eth1) hat keine IP – auf dem Host UPDATE=1 mit VPN_LAN=1 prüfen; net1 muss an der richtigen LAN2-Bridge hängen."),
        ("VPN-LAN DHCP", "DHCP-Dienst für das VPN-LAN ist nicht aktiv – im CT 'journalctl -u proxvpn-dhcp -b --no-pager' prüfen (dnsmasq-base installiert? eth1 up?)."),
    ]
    hint = "Alle Prüfpunkte ok – Tunnel sollte laufen. Bleibt es getrennt, steht die Ursache im Log unten."
    journal_lower = (out or err or "").lower()
    if "resolvconf" in journal_lower:
        hint = "wg-quick scheitert an fehlendem resolvconf (die Proton-Config setzt DNS = …). Auf dem Host UPDATE=1 ausführen – der Installer installiert resolvconf nach."
    elif "cannot add" in journal_lower or "rtnetlink" in journal_lower:
        hint = "wg-quick konnte eine Route nicht setzen (meist ::/0 aus den Proton-AllowedIPs auf IPv4-only-LAN). Config erneut speichern – die UI entfernt ::/0 dann automatisch, wenn der Container keine globale IPv6 hat."
    if hint.startswith("Alle Prüfpunkte"):
        for name_part, text in hint_map:
            failed = next((c for c in checks if name_part in c["name"] and c["ok"] is False), None)
            if failed:
                hint = text
                break

    return {"ok": True, "checks": checks, "journal": out or err, "hint": hint, "status": st}


@app.get("/api/logs")
def logs():
    rc, out, err = _run(["journalctl", "-b", "-u", "proxvpn", "-n", "100", "--no-pager"])
    return {"logs": out or err}


@app.get("/")
def index():
    index_file = STATIC_DIR / "index.html"
    if index_file.exists():
        return FileResponse(index_file, headers={"Cache-Control": "no-store"})
    return JSONResponse({"error": "frontend not built"}, status_code=500)


_assets = STATIC_DIR / "assets"
_assets.mkdir(parents=True, exist_ok=True)
app.mount("/assets", StaticFiles(directory=str(_assets)), name="assets")

if __name__ == "__main__":
    # installer entrypoint: python3 main.py regen
    import sys
    if len(sys.argv) > 1 and sys.argv[1] == "regen":
        result = regen_firewall()
        print(json.dumps(result))
        sys.exit(0 if result.get("ok") else 1)
