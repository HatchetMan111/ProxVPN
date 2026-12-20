#!/usr/bin/env bash
# Offline harness for ProxVPN: no Proxmox host, no network, no root.
# Runs the FastAPI backend with mocked system commands and checks the
# installer's static invariants.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  [ok] $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

echo "== 1. Python syntax =="
python3 -c "import fastapi" 2>/dev/null || { echo "  [skip] fastapi missing - pip install -r app/backend/requirements.txt httpx"; exit 0; }
python3 -m py_compile "$REPO/app/backend/main.py" 2>/dev/null && ok "main.py compiles" || bad "main.py compiles"

echo "== 2. Installer static invariants =="
bash -n "$REPO/install/proxvpn.sh" && ok "installer parses" || bad "installer parses"
grep -q 'UPDATE=1' "$REPO/install/proxvpn.sh" && ok "UPDATE mode documented" || bad "UPDATE mode documented"
grep -q 'CT_NAME="${CT_NAME:-${APP}}"' "$REPO/install/proxvpn.sh" && ok "CT_NAME env override honored" || bad "CT_NAME env override honored"
grep -q 'app/backend/static/index.html' "$REPO/install/proxvpn.sh" && ok "installer verifies prebuilt frontend" || bad "installer verifies prebuilt frontend"
grep -q 'nodejs npm' "$REPO/install/proxvpn.sh" && bad "installer still installs nodejs/npm" || ok "no Node in CT"
grep -q 'Web UI password' "$REPO/install/proxvpn.sh" && ok "installer prints UI password" || bad "installer prints UI password"
grep -q 'proxvpn6' "$REPO/app/backend/main.py" && ok "IPv6 kill switch present (backend template)" || bad "IPv6 kill switch present"
grep -q 'ALLOW_CIDR' "$REPO/install/proxvpn.sh" && ok "ALLOW_CIDR forwarding limit present" || bad "ALLOW_CIDR forwarding limit present"
grep -q 'write_auth_file' "$REPO/install/proxvpn.sh" && ok "auth file written via argv (stdin-safe)" || bad "auth file written via argv"
grep -q 'write_killswitch' "$REPO/install/proxvpn.sh" && ok "kill switch shared by install+update" || bad "kill switch shared by install+update"
grep -q 'PROXVPN_WEB_PORT' "$REPO/install/proxvpn.sh" && ok "unit exports PROXVPN_WEB_PORT" || bad "unit exports PROXVPN_WEB_PORT"
grep -q 'main.py regen' "$REPO/install/proxvpn.sh" && ok "installer regenerates firewall via backend" || bad "installer regenerates firewall via backend"
grep -q 'proxvpn-watchdog.timer' "$REPO/install/proxvpn.sh" && ok "watchdog timer installed" || bad "watchdog timer installed"
grep -q 'write_settings_file' "$REPO/install/proxvpn.sh" && ok "settings.json bootstrap present" || bad "settings.json bootstrap present"
grep -q 'python3 - "$1" "$2" "$3" "$4" "$5" "$6"' "$REPO/install/proxvpn.sh" && ok "settings heredoc gets all six args" || bad "settings heredoc arg list"
test -f "$REPO/app/backend/static/index.html" && ok "dist committed" || bad "dist committed"
grep -q 'proxvpn_token' "$REPO/app/frontend/src/App.jsx" && ok "frontend login gate present" || bad "frontend login gate present"
grep -q 'toastId.current' "$REPO/app/frontend/src/App.jsx" && ! grep -q 'toastSeq' "$REPO/app/frontend/src/App.jsx" && ok "toast id uses ref (no number.current crash)" || bad "toast ref usage"
grep -q 'AdGuard / Pi-hole einbinden' "$REPO/app/frontend/src/App.jsx" && ok "embedded setup guide present" || bad "embedded setup guide present"
grep -q 'Schnellstart' "$REPO/app/frontend/src/App.jsx" && ok "quick-start steps present" || bad "quick-start steps present"
grep -q 'LC_ALL=C.UTF-8' "$REPO/install/proxvpn.sh" && ok "installer sets C.UTF-8 locale in CT" || bad "installer sets C.UTF-8 locale in CT"
grep -q 'print_summary' "$REPO/install/proxvpn.sh" && ok "installer summary box present" || bad "installer summary box present"
grep -q 'PROXVPN_NO_IPV6' "$REPO/install/proxvpn.sh" && ok "NO_IPV6 wired through unit+regen" || bad "NO_IPV6 wired through unit+regen"
grep -q 'nesting=1,keyctl=1' "$REPO/install/proxvpn.sh" && ok "keyctl feature set" || bad "keyctl feature set"
grep -q '10:200' "$REPO/install/proxvpn.sh" && ok "TUN cgroup passthrough present" || bad "TUN cgroup passthrough present"
grep -q 'ensure_tun_device' "$REPO/install/proxvpn.sh" && ok "UPDATE retrofits TUN device" || bad "UPDATE retrofits TUN device"
grep -q 'export LC_ALL="${LC_ALL:-C.UTF-8}"' "$REPO/install/proxvpn.sh" && ok "installer sets clean host locale (no Perl warnings)" || bad "installer sets clean host locale"
grep -q 'resolvconf' "$REPO/install/proxvpn.sh" && ok "resolvconf installed (Proton DNS directive)" || bad "resolvconf installed"
grep -q 'fetch_app_sources' "$REPO/install/proxvpn.sh" && ok "tarball fetch shared helper" || bad "tarball fetch shared helper"
grep -q '! -name venv' "$REPO/install/proxvpn.sh" && ok "UPDATE replaces app tree cleanly (keeps venv)" || bad "app tree cleanup present"
grep -q 'gzip -t' "$REPO/install/proxvpn.sh" && ok "tarball integrity verified before extract" || bad "tarball integrity verified before extract"
grep -q 'pct logs' "$REPO/install/proxvpn.sh" && bad "catch uses invalid pct logs" || ok "catch avoids invalid pct logs"
grep -q 'remove_tun_conf_lines' "$REPO/install/proxvpn.sh" && ok "TUN passthrough rollback present" || bad "TUN passthrough rollback present"
grep -q 'warn_if_unreachable_from_host' "$REPO/install/proxvpn.sh" && ok "host-side UI reachability check present" || bad "host-side UI reachability check present"
grep -q 'UPDATE_PKGS="curl wget' "$REPO/install/proxvpn.sh" && ok "UPDATE installs wget (fetch helper dependency)" || bad "UPDATE installs wget"
grep -q -- '--no-install-recommends' "$REPO/install/proxvpn.sh" && ok "apt skips recommends (no gcc/kernel bloat)" || bad "apt no-install-recommends"
grep -q 'wireguard-tools nftables' "$REPO/install/proxvpn.sh" && ok "uses wireguard-tools (not kernel-pulling metapackage)" || bad "wireguard-tools used"
grep -q 'apt_install "$FRESH_PKGS"' "$REPO/install/proxvpn.sh" && ok "fresh install uses apt retry helper" || bad "fresh install uses apt retry helper"
grep -q 'wait_ct_network' "$REPO/install/proxvpn.sh" && ok "installer waits for DHCP+DNS before apt" || bad "installer waits for network"
grep -q 'resolvconf -u' "$REPO/install/proxvpn.sh" && ok "installer heals resolv.conf after resolvconf install" || bad "resolvconf DNS heal present"
grep -q 'write_resolvfix' "$REPO/install/proxvpn.sh" && ok "boot-time resolv.conf guard (PVE pre-start hook)" || bad "resolvfix guard present"
grep -q 'proxvpn-resolvfix.service' "$REPO/install/proxvpn.sh" && ok "resolvfix systemd unit installed" || bad "resolvfix unit installed"
grep -q '_ensure_mtu' "$REPO/app/backend/main.py" && ok "backend injects safe MTU 1280 when config omits it" || bad "MTU sanitizer present"
grep -q 'table ip6 proxvpn6 {' "$REPO/app/backend/main.py" && ! grep -q 'table inet proxvpn6 {' "$REPO/app/backend/main.py" && ok "IPv6 kill switch uses ip6 family (does not drop IPv4 forwarding)" || bad "ip6 family table"
grep -q '^flush ruleset' "$REPO/app/backend/main.py" && bad "regen still flushes whole ruleset" || ok "regen preserves foreign/wg-quick nft tables"
grep -q 'DNS resolution failed' "$REPO/app/backend/main.py" && ok "test verdict names DNS failure explicitly" || bad "test DNS verdict"
grep -q 'WATCHDOG_ENV_SET' "$REPO/install/proxvpn.sh" && ok "explicit WATCHDOG/KILL_SWITCH override UI settings" || bad "env settings override present"
grep -q 'disable --now proxvpn-watchdog.timer' "$REPO/install/proxvpn.sh" && ok "watchdog timer respects disabled setting" || bad "watchdog respects disabled setting"
grep -q 'WATCHDOG_ACTIVE' "$REPO/install/proxvpn.sh" && ok "summary reflects actual watchdog state" || bad "summary watchdog state"
grep -q '"-b", "-u", f"wg-quick@{WG_IF}"' "$REPO/app/backend/main.py" && ok "diagnose reads current-boot journal only" || bad "diagnose journal current boot"
grep -q -- '--interface", "eth0"' "$REPO/app/backend/main.py" && ok "direct IP probe bound to eth0" || bad "direct IP probe bound to eth0"
grep -q 'VPN_LAN' "$REPO/install/proxvpn.sh" && ok "optional dedicated VPN-LAN flag present" || bad "VPN_LAN flag present"
grep -q 'ensure_lan2_bridge' "$REPO/install/proxvpn.sh" && ok "VPN-LAN bridge helper present" || bad "VPN-LAN bridge helper present"
grep -q 'write_lan2_config' "$REPO/install/proxvpn.sh" && ok "VPN-LAN DHCP config helper present" || bad "VPN-LAN DHCP helper present"
grep -q 'dnsmasq-base' "$REPO/install/proxvpn.sh" && ok "VPN-LAN installs dnsmasq-base" || bad "dnsmasq-base installed"
grep -q -- '--net1' "$REPO/install/proxvpn.sh" && ok "VPN-LAN adds second CT interface net1" || bad "net1 configured"
grep -q 'proxvpn-dhcp.service' "$REPO/install/proxvpn.sh" && ok "VPN-LAN DHCP systemd unit present" || bad "VPN-LAN DHCP unit present"
grep -q '_lan2_config' "$REPO/app/backend/main.py" && ok "backend reads VPN-LAN config" || bad "backend LAN2 config reader"
grep -q 'lan2_isolation' "$REPO/app/backend/main.py" && ok "VPN-LAN isolation rules present" || bad "VPN-LAN isolation rules"

echo "== 3. Backend behaviour (mocked) =="
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/etc"
cat > "$TMP/bin/wg" <<'EOF'
#!/bin/bash
if [[ "$1" == "show" ]]; then
  [[ -f "$MOCK_WG_UP" ]] || { echo "Unable to access interface: No such device" >&2; exit 1; }
  cat <<'OUT'
interface: proton
  public key: abc
  private key: (hidden)
  listening port: 51820
peer: xyz
  endpoint: 1.2.3.4:51820
  allowed ips: 0.0.0.0/0
  latest handshake: 30 seconds ago
  transfer: 1.2 GiB received, 300 MiB sent
OUT
fi
EOF
cat > "$TMP/bin/nft" <<'EOF'
#!/bin/bash
if [[ "$1" == "-f" ]]; then
  # validate the rendered file roughly like nft would: must parse as conf text
  grep -q "table inet proxvpn" "$2" || exit 1
  exit 0
fi
if [[ "$1" == "list" && "$2" == "chain" ]]; then
  cat <<'OUT'
table inet proxvpn {
  chain forward {
    type filter hook forward priority 0; policy drop;
    ct state established,related accept
    iifname "eth0" oifname "proton" counter packets 1234 bytes 5678000 accept comment "tunnel_fwd"
    iifname "proton" oifname "eth0" counter packets 1000 bytes 300000 accept comment "tunnel_rev"
    ip daddr 192.168.178.111 udp dport 53 counter packets 50 bytes 4000 accept comment "dns"
    ip daddr 192.168.178.111 tcp dport 53 counter packets 2 bytes 200 accept comment "dns"
  }
}
OUT
  exit 0
fi
exit 0
EOF
cat > "$TMP/bin/systemctl" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$TMP/bin/ip" <<'EOF'
#!/bin/bash
if [[ "$1" == "-6" ]]; then exit 0; fi  # simulate IPv4-only container
if [[ "$*" == *"route show"* ]]; then
  echo "default via 10.120.1.1 dev eth0"
  [[ -f "$MOCK_WG_UP" ]] && echo "default dev proton table 51820 scope link"
  exit 0
fi
echo '2: eth0    inet 10.120.1.135/24 brd 10.120.1.255 scope global eth0'
EOF
cat > "$TMP/bin/wg-quick" <<'EOF'
#!/bin/bash
if [[ "$1" == "strip" && -n "${MOCK_STRIP_FAIL:-}" && -f "$MOCK_STRIP_FAIL" ]]; then
  echo "wg-quick: invalid config" >&2; exit 1
fi
exit 0
EOF
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
# --interface proton -> tunnel answer; --interface eth0 -> direct answer
iface=""; prev=""
for a in "$@"; do
  [[ "$prev" == "--interface" ]] && iface="$a"
  prev="$a"
done
case "$iface" in
  proton) echo "203.0.113.7" ;;
  eth0)   echo "198.51.100.9" ;;
  *)      echo "192.0.2.55" ;;
esac
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"
export MOCK_WG_UP="$TMP/wg.up"; touch "$MOCK_WG_UP"
export MOCK_STRIP_FAIL="$TMP/strip.fail"
export PROXVPN_AUTH_FILE="$TMP/etc/auth.json"
export PROXVPN_WG_CONF="$TMP/wg/proton.conf"; mkdir -p "$TMP/wg"
export PROXVPN_SETTINGS_FILE="$TMP/etc/settings.json"
export PROXVPN_NFT_CONF="$TMP/etc/nftables.conf"
export PROXVPN_LAN2_FILE="$TMP/etc/lan2.json"

python3 - "$REPO/app/backend" <<'PY' || bad "backend test run"
import importlib.util, json, os, sys, pathlib
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location("proxvpn_main", sys.argv[1] + "/main.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
fails = []
def ck(name, cond):
    print(("  [ok] " if cond else "  [FAIL] ") + name)
    if not cond: fails.append(name)

from fastapi.testclient import TestClient
c = TestClient(m.app)

# --- open mode (no auth file yet) ---
r = c.get("/api/status"); ck("status 200 without auth", r.status_code == 200)
st = r.json()
ck("status shows tunnel up", st["up"] is True)
ck("status shows killswitch active", st["killswitch_active"] is True)
ck("status shows gateway ip", st["gateway_ip"] == "10.120.1.135")
ck("status shows endpoint", st["endpoint"] == "1.2.3.4:51820")
ck("health open", c.get("/api/health").json() == {"ok": True})

r = c.post("/api/test"); ck("test 200", r.status_code == 200)
t = r.json()
ck("test verdict tunnel", "tunnel" in t["verdict"])
ck("test public ip from tunnel", t["public"]["ip"] == "203.0.113.7")
ck("test marks via=tunnel", t["public"]["via"] == "tunnel")
ck("test direct ip bound to eth0", t["public"]["direct_ip"] == "198.51.100.9")

r = c.post("/api/config", json={"config": "nope"}); ck("bad config rejected 400", r.status_code == 400)
r = c.post("/api/config", json={"config": "[Interface]\nPrivateKey = first\n[Peer]\nPublicKey = y"}); ck("good config accepted", r.status_code == 200)
ck("config save restarts running tunnel", r.json().get("tunnel_restarted") is True)
pathlib.Path(os.environ["MOCK_STRIP_FAIL"]).touch()
r = c.post("/api/config", json={"config": "[Interface]\nPrivateKey = SECOND-broken\n[Peer]\nPublicKey = z"})
ck("broken config rejected 400", r.status_code == 400)
ck("previous good config restored", "PrivateKey = first" in pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text())
pathlib.Path(os.environ["MOCK_STRIP_FAIL"]).unlink()

r = c.post("/api/config", json={"config": "[Interface]\nprivatekey = lower\n[Peer]\nPublicKey = y"})
ck("lowercase privatekey accepted", r.status_code == 200)

# Windows-pasted Proton config: BOM + CRLF must be normalized before strip
r = c.post("/api/config", json={"config": "\ufeff[Interface]\r\nPrivateKey = crlfkey\r\n[Peer]\r\nPublicKey = y\r\nEndpoint = example.invalid:51820\r\n"})
saved = pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text()
ck("CRLF/BOM config accepted", r.status_code == 200)
ck("CRLF normalized to LF", "\r" not in saved and saved.startswith("[Interface]"))

# MTU: Proton configs without MTU get the safe 1280 default; explicit MTU kept
r = c.post("/api/config", json={"config": "[Interface]\nPrivateKey = mtu-test\nMTU = 1380\n[Peer]\nPublicKey = y"})
saved = pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text()
ck("explicit MTU preserved", r.status_code == 200 and "MTU = 1380" in saved and "MTU = 1280" not in saved)
r = c.post("/api/config", json={"config": "[Interface]\nPrivateKey = mtu-default\n[Peer]\nPublicKey = y"})
saved = pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text()
ck("missing MTU gets 1280", r.status_code == 200 and "MTU = 1280" in saved and "MTU = 1280 ergänzt" in (r.json().get("config_adjusted") or ""))

# strip rejects but own parser accepts (prose around a valid config) -> saved cleaned
pathlib.Path(os.environ["MOCK_STRIP_FAIL"]).touch()
KEY = "A" * 43 + "="
r = c.post("/api/config", json={"config": f"Hier ist meine Config:\n[Interface]\nPrivateKey = {KEY}\n[Peer]\nPublicKey = {KEY}\nEndpoint = example.invalid:51820\nDanke!"})
saved = pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text()
ck("prose-prefixed config accepted via parser fallback", r.status_code == 200 and bool(r.json().get("strip_warning")))
ck("prose stripped from saved config", saved.startswith("[Interface]") and "Hier ist meine" not in saved and "Danke" not in saved)
pathlib.Path(os.environ["MOCK_STRIP_FAIL"]).unlink()

r = c.post("/api/connect"); ck("connect ok", r.status_code == 200 and r.json()["ok"])
r = c.post("/api/disconnect"); ck("disconnect ok", r.status_code == 200)

# --- auth mode ---
m.AUTH_FILE.write_text(json.dumps({"password": "secret123", "tokens": {}}))
c2 = TestClient(m.app)
ck("api blocked without token", c2.get("/api/status").status_code == 401)
r = c2.get("/")
ck("SPA / served without token", r.status_code == 200 and "text/html" in r.headers.get("content-type", ""))
r = c2.get("/api/auth")
ck("auth probe open without token", r.status_code == 200 and r.json()["auth_enabled"] is True)
ck("health still open", c2.get("/api/health").status_code == 200)
ck("diagnose blocked without token", c2.post("/api/diagnose").status_code == 401)
ck("login wrong pw 401", c2.post("/api/login", json={"password": "x"}).status_code == 401)
r = c2.post("/api/login", json={"password": "secret123"})
ck("login ok", r.status_code == 200 and r.json().get("token"))
if r.status_code != 200:
    print("   login response:", r.status_code, r.text[:300]); sys.exit(1)
tok = r.json()["token"]
ck("api with token 200", c2.get("/api/status", headers={"Authorization": f"Bearer {tok}"}).status_code == 200)
ck("api with wrong token 401", c2.get("/api/status", headers={"Authorization": "Bearer nope"}).status_code == 401)
r = c2.post("/api/logout", headers={"Authorization": f"Bearer {tok}"})
ck("logout ok", r.status_code == 200)
ck("token dead after logout", c2.get("/api/status", headers={"Authorization": f"Bearer {tok}"}).status_code == 401)
ck("auth file mode 600", oct(m.AUTH_FILE.stat().st_mode)[-3:] == "600")

# --- settings + firewall engine (auth is on by now -> use a token client) ---
tok3 = c2.post("/api/login", json={"password": "secret123"}).json()["token"]
H3 = {"Authorization": f"Bearer {tok3}"}
r = c2.get("/api/settings", headers=H3)
ck("settings GET returns defaults", r.status_code == 200 and r.json()["killswitch"] is True)
nft_conf = pathlib.Path(os.environ["PROXVPN_NFT_CONF"])
if not nft_conf.exists():
    reg = m.regen_firewall(); ck("regen initial ok", reg["ok"] is True)
ck("regen renders forward drop", "policy drop" in nft_conf.read_text())
ck("regen renders v6 table as ip6 family", "table ip6 proxvpn6" in nft_conf.read_text() and "table inet proxvpn6 {" not in nft_conf.read_text())
ck("regen renders dns bypass", "dport 53" not in nft_conf.read_text())  # no dns configured yet
ck("status has no VPN-LAN without lan2.json", c.get("/api/status").json().get("lan2") is None)

# --- optional dedicated VPN-LAN (Variante B) rendering ---
lan2_path = pathlib.Path(os.environ["PROXVPN_LAN2_FILE"])
lan2_path.write_text(json.dumps({
    "enabled": True, "interface": "eth1", "cidr": "10.20.0.0/24", "gateway": "10.20.0.1",
    "dns": ["1.1.1.1", "9.9.9.9"], "bridge": "vmbr1",
    "dhcp_start": "10.20.0.100", "dhcp_end": "10.20.0.200",
}))
reg = m.regen_firewall()
conf = nft_conf.read_text()
ck("lan2 regen ok", reg["ok"] is True)
ck("lan2 forward rule rendered", 'iifname "eth1" ip saddr 10.20.0.0/24 oifname "proton" counter accept comment "tunnel_fwd"' in conf)
ck("lan2 reverse rule rendered", 'iifname "proton" oifname "eth1" counter accept comment "tunnel_rev"' in conf)
ck("lan2 isolation rules rendered", conf.count('comment "lan2_isolation"') == 2)
ck("lan2 UI port blocked on eth1", 'iifname "eth1" tcp dport 8090 drop comment "lan2_mgmt"' in conf)
st_l2 = c.get("/api/status", headers=H3).json()
ck("status exposes lan2 config", (st_l2.get("lan2") or {}).get("gateway") == "10.20.0.1" and st_l2["lan2"]["interface"] == "eth1")
conf_off = m._render_nftables({**m._merged_settings(), "killswitch": False})
ck("lan2 isolation holds even with kill switch off", "policy accept" in conf_off and conf_off.count('comment "lan2_isolation"') == 2)
lan2_path.unlink()
m.regen_firewall()
ck("lan2 rules removed after unlink", "lan2_isolation" not in nft_conf.read_text())

r = c2.post("/api/settings", headers=H3, json={"dns_servers": ["not-an-ip"]})
ck("bad dns rejected 400", r.status_code == 400)
r = c2.post("/api/settings", headers=H3, json={"allow_cidr": "300.1.2.3/24"})
ck("bad cidr rejected 400", r.status_code == 400)

# kill switch OFF + DNS allowed + cidr
r = c2.post("/api/settings", headers=H3, json={"killswitch": False, "dns_servers": ["192.168.178.111", "192.168.178.112"], "allow_cidr": "192.168.178.0/24"})
ck("settings POST ok", r.status_code == 200 and r.json()["ok"] is True)
conf = nft_conf.read_text()
ck("killswitch off = accept policy", "policy accept" in conf)
ck("cidr rule rendered", "ip saddr 192.168.178.0/24" in conf)
ck("dns bypass rules rendered", conf.count("dport 53") == 4)  # 2 servers x udp+tcp
st = json.loads(pathlib.Path(os.environ["PROXVPN_SETTINGS_FILE"]).read_text())
ck("settings persisted", st["killswitch"] is False and st["watchdog"] is True)
ck("dns normalized", st["dns_servers"] == ["192.168.178.111", "192.168.178.112"])

# kill switch back ON
r = c2.post("/api/settings", headers=H3, json={"killswitch": True})
ck("killswitch re-enabled", r.status_code == 200 and "policy drop" in nft_conf.read_text())

# dns_servers as comma string (API robustness)
r = c2.post("/api/settings", headers=H3, json={"dns_servers": "192.168.178.111, 192.168.178.112"})
ck("string dns accepted+split", r.status_code == 200 and r.json()["settings"]["dns_servers"] == ["192.168.178.111", "192.168.178.112"])

# IPv6 dns + cidr use ip6 family keywords
r = c2.post("/api/settings", headers=H3, json={"dns_servers": ["2001:db8::53"], "allow_cidr": "2001:db8::/32"})
conf = nft_conf.read_text()
ck("ipv6 dns uses ip6 keyword", "ip6 daddr 2001:db8::53" in conf)
ck("ipv6 cidr uses ip6 keyword", "ip6 saddr 2001:db8::/32" in conf)

# NO_IPV6 drops the proxvpn6 table, unset restores it
os.environ["PROXVPN_NO_IPV6"] = "1"
reg = m.regen_firewall()
ck("NO_IPV6 regen excludes v6 table", reg["ok"] and "table ip6 proxvpn6 {" not in nft_conf.read_text())
os.environ.pop("PROXVPN_NO_IPV6", None)
m.regen_firewall()
ck("v6 table restored", "proxvpn6" in nft_conf.read_text())
c2.post("/api/settings", headers=H3, json={"dns_servers": ["192.168.178.111"], "allow_cidr": ""})

# dnstest on an explicit draft list (not yet saved)
r = c2.post("/api/dnstest", headers=H3, json={"servers": ["127.0.0.1"]})
ck("dnstest draft server tested", r.status_code == 200 and r.json()["results"][0]["server"] == "127.0.0.1")
r = c2.post("/api/dnstest", headers=H3, json={"servers": ["bogus"]})
ck("dnstest bad draft 400", r.status_code == 400)

r = c2.post("/api/dnstest", headers=H3)
ck("dnstest returns structure", r.status_code == 200 and isinstance(r.json()["results"], list))

r = c2.get("/api/stats", headers=H3)
ck("stats parsed", r.status_code == 200 and r.json()["counters"].get("tunnel_fwd", {}).get("packets") == 1234)
ck("stats dns counter", r.json()["counters"].get("dns", {}).get("bytes") == 4200)

# regen CLI entrypoint (installer path)
import subprocess as sp
env = {k: v for k, v in os.environ.items()}
pr = sp.run([sys.executable, sys.argv[1] + "/main.py", "regen"], capture_output=True, text=True, env=env)
ck("main.py regen exit 0", pr.returncode == 0 and '"ok": true' in pr.stdout)

# --- auto-start on config save while tunnel is down + diagnose ---
WG_UP_REAL = os.environ["MOCK_WG_UP"]
os.environ["MOCK_WG_UP"] = "/nonexistent"
r = c2.post("/api/config", headers=H3, json={"config": "[Interface]\nPrivateKey = auto\n[Peer]\nPublicKey = y\nEndpoint = example.invalid:51820"})
ck("config save auto-starts tunnel when down", r.status_code == 200 and r.json().get("tunnel_started") is True)

# Proton ::/0 on IPv4-only container: sanitized, tunnel still starts
r = c2.post("/api/config", headers=H3, json={"config": "[Interface]\nPrivateKey = v6test\n[Peer]\nPublicKey = y\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = example.invalid:51820"})
saved = pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text()
ck("::/0 sanitized on IPv4-only CT", r.status_code == 200 and "::/0" not in saved and "0.0.0.0/0" in saved)
ck("sanitize reported to UI", bool(r.json().get("config_adjusted")))

# Full Proton-shaped config: IPv6 in Address/DNS must go too (IPv4-only CT)
KEY = "A" * 43 + "="
proton_conf = ("[Interface]\nPrivateKey = " + KEY + "\nAddress = 10.2.0.2/32, 2a07:b944::2:2/128\n"
               "DNS = 10.2.0.1, 2a07:b944::2:1\n[Peer]\nPublicKey = " + KEY +
               "\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = 149.88.27.236:51820\nPersistentKeepalive = 25")
r = c2.post("/api/config", headers=H3, json={"config": proton_conf})
saved = pathlib.Path(os.environ["PROXVPN_WG_CONF"]).read_text()
ck("proton v6 entries sanitized (Address/DNS/AllowedIPs)", r.status_code == 200 and "2a07" not in saved and "::/0" not in saved)
ck("proton v4 entries kept", "Address = 10.2.0.2/32" in saved and "DNS = 10.2.0.1" in saved and "0.0.0.0/0" in saved)
r = c2.post("/api/diagnose", headers=H3)
names = [c["name"] for c in r.json()["checks"]] if r.status_code == 200 else []
ck("diagnose returns check chain", r.status_code == 200 and "WireGuard-Config vorhanden" in names and "/dev/net/tun vorhanden (LXC-Gerät)" in names)
ck("diagnose config check ok", r.json()["checks"][0]["ok"] is True)
ck("diagnose includes journal+hint", isinstance(r.json()["journal"], str) and bool(r.json()["hint"]))
# tunnel up: wg-quick policy route (table 51820) must count as tunnel default route
os.environ["MOCK_WG_UP"] = WG_UP_REAL
r = c2.post("/api/diagnose", headers=H3)
route_chk = next((c for c in r.json()["checks"] if c["name"] == "Default-Route über Tunnel"), {})
ck("diagnose sees policy route via tunnel", route_chk.get("ok") is True and "proton" in route_chk.get("detail", ""))
os.environ["MOCK_WG_UP"] = "/nonexistent"

# --- tunnel down path ---
import os; os.environ["MOCK_WG_UP"] = "/nonexistent"
st = m._wg_status(); ck("wg down reported", st["up"] is False)
m.WG_CONF.unlink(missing_ok=True)   # token was consumed by the logout test above
tok2 = c2.post("/api/login", json={"password": "secret123"}).json()["token"]
r = c2.post("/api/test", headers={"Authorization": f"Bearer {tok2}"})
if r.status_code != 200:
    print("   test response:", r.status_code, r.text[:300]); sys.exit(1)
t = r.json()
ck("test down verdict honest", "no answer" in t["verdict"] or not t["public"]["reachable"])

if fails:
    print(f"  {len(fails)} backend checks failed"); sys.exit(1)
print("  all backend checks passed")
PY
[[ $? -eq 0 ]] && ok "backend suite passed" || true

echo
echo "RESULT: $PASS ok, $FAIL failed"
[[ $FAIL -eq 0 ]]