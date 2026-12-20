#!/usr/bin/env bash

# Copyright (c) 2026 Tobi As / Bildung4.0
# Author: Tobi As
# License: MIT
# Source: https://github.com/HatchetMan111/ProxVPN
#
# proxvpn - Simple VPN Gateway LXC (WireGuard + ProtonVPN) with Web UI
# Community-Script style for Proxmox VE
#
# Install (on the Proxmox host):
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
#
# Update an existing proxvpn container (keeps tunnel config; password is kept
# or bootstrapped if the container was installed before auth existed):
#   UPDATE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
#
# Debug install (full trace):
#   bash -x <(wget -qO- https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)
#
# Optional env overrides:
#   CT_ID=125 CORES=2 RAM=1024 DISK=4 BRIDGE=vmbr0 VLAN=10 bash -c "$(wget -qLO - ...)"
#   REINSTALL=1 bash -c "$(wget -qLO - ...)"   # remove existing proxvpn CT and rebuild
#   ALLOW_CIDR=192.168.1.0/24 bash -c ...      # only this subnet may use the gateway
#   WEB_PASSWORD=mypass bash -c ...             # set the Web UI password explicitly
#   NO_IPV6=1 bash -c ...                       # skip the IPv6 kill switch

set -euo pipefail

# Proxmox ships Perl tools (pct/pvesh) that warn loudly when the login shell
# has a broken locale (e.g. LC_CTYPE=de_DE.UTF-8 without that locale installed).
# A deterministic UTF-8 locale keeps installer output clean and grep/sort stable.
export LC_ALL="${LC_ALL:-C.UTF-8}"
export LANG="${LANG:-C.UTF-8}"

# ----------------------- VARIABLES -----------------------
APP="proxvpn"
APP_OWNER="HatchetMan111"
REPO_URL="https://github.com/${APP_OWNER}/${APP}"
REPO_TARBALL="${REPO_URL}/archive/refs/heads/main.tar.gz"
WEB_PORT="${WEB_PORT:-8090}"
WG_IF="proton"                 # wireguard interface name (matches /etc/wireguard/proton.conf)
ALLOW_CIDR="${ALLOW_CIDR:-}"   # empty = any LAN client may use the gateway
DNS_SERVERS="${DNS_SERVERS:-}" # comma-separated LAN DNS IPs (AdGuard/Pi-hole) bypassing the tunnel
NO_IPV6="${NO_IPV6:-0}"        # 1 = do not install the IPv6 kill switch
KILL_SWITCH_ENV_SET=0; [[ -n "${KILL_SWITCH:-}" ]] && KILL_SWITCH_ENV_SET=1
WATCHDOG_ENV_SET=0; [[ -n "${WATCHDOG:-}" ]] && WATCHDOG_ENV_SET=1
KILL_SWITCH="${KILL_SWITCH:-1}" # 0 = kill switch off (forwarding allowed directly)
WATCHDOG="${WATCHDOG:-1}"      # 0 = no tunnel auto-reconnect watchdog
VPN_LAN="${VPN_LAN:-0}"        # 1 = dedicated VPN-LAN (Variante B): eth1 + DHCP + isolation
LAN2_BRIDGE="${LAN2_BRIDGE:-vmbr1}"        # Proxmox bridge for the dedicated VPN-LAN
LAN2_PORT="${LAN2_PORT:-}"                 # physical port to add to LAN2_BRIDGE if bridge is missing
LAN2_IP="${LAN2_IP:-10.20.0.1/24}"         # eth1 address inside CT
LAN2_DHCP_START="${LAN2_DHCP_START:-}"     # default: .100 in subnet
LAN2_DHCP_END="${LAN2_DHCP_END:-}"         # default: .200 in subnet
LAN2_DNS="${LAN2_DNS:-1.1.1.1,9.9.9.9}"    # DNS handed out to VPN-LAN clients (goes through tunnel)
LAN2_CIDR=""; LAN2_GATEWAY=""; LAN2_NETMASK=""; LAN2_DNS_NORM=""; LAN2_ACTIVE=0
UPDATE="${UPDATE:-0}"          # 1 = update an existing proxvpn container in place
REINSTALL="${REINSTALL:-0}"    # 1 = destroy existing proxvpn CT and rebuild

CT_ID="${CT_ID:-auto}"         # next free ID if "auto"
CT_NAME="${CT_NAME:-${APP}}"
CORES="${CORES:-2}"
RAM="${RAM:-1024}"             # MiB
DISK="${DISK:-4}"              # GiB
BRIDGE="${BRIDGE:-vmbr0}"
VLAN="${VLAN:-}"
TAGS="${TAGS:-proxvpn;vpn}"
ROOTFS_STORAGE="${ROOTFS_STORAGE:-auto}"   # "auto" = first lvm/lvmthin storage, fallback local-lvm

UI_PW=""

# ----------------------- HELPERS -----------------------
YW=$(echo "\033[33m"); RD=$(echo "\033[01;31m"); GN=$(echo "\033[1;92m"); CL=$(echo "\033[m")
header_info() {
  clear 2>/dev/null || true
  echo -e "${RD}  ____            ____  __  __ ${CL}
 ${RD}|  _ \ _ __ ___ | __ )|  \/  |${CL}
 ${RD}| |_) | '_ \` _ \|  _ \| |\/| |${CL}
 ${RD}|  __/| | | | | | |_) | |  | |${CL}
 ${RD}|_|   |_| |_| |_|____/|_|  |_|${CL}
        ${GN}VPN Gateway LXC with Web UI${CL}"
}
msg_info()    { echo -e "  ${YW}[INFO]${CL} $1"; }
msg_ok()      { echo -e "  ${GN}[OK]${CL} $1"; }
msg_error()   { echo -e "  ${RD}[ERROR]${CL} $1"; }

# Full error chain on any failure: line, command, exit code, logs
trap 'catch $? $LINENO "$BASH_COMMAND"' ERR
catch() {
  local CMD_HEAD
  CMD_HEAD=$(printf '%s' "$3" | head -n 1)
  msg_error "Install failed at line $2"
  msg_error "Command: ${CMD_HEAD}"
  msg_error "Exit code: $1"
  if pct status "$CT_ID" >/dev/null 2>&1; then
    pct status "$CT_ID" 2>&1 | sed 's/^/    /' || true
    echo -e "  ${RD}--- proxvpn service log, this boot (if any) ---${CL}"
    pct exec "$CT_ID" -- journalctl -b -u proxvpn --no-pager -n 40 2>&1 | tail -n 40 || true
    echo -e "  ${RD}--- system errors, this boot (if any) ---${CL}"
    pct exec "$CT_ID" -- journalctl -b -p err --no-pager -n 20 2>&1 | tail -n 20 || true
  fi
  echo -e "  ${RD}--- rerun with full trace ---${CL}"
  echo "  bash -x <(wget -qO- https://raw.githubusercontent.com/${APP_OWNER}/${APP}/main/install/${APP}.sh)"
  exit "$1"
}

find_ct() { pct list 2>/dev/null | awk -v name="$CT_NAME" 'NR>1 && $NF==name {print $1; exit}'; }

# Password: explicit via WEB_PASSWORD, else random (host python3, PVE ships it)
gen_password() {
  if [[ -n "${WEB_PASSWORD:-}" ]]; then
    printf '%s' "$WEB_PASSWORD"
  else
    python3 -c 'import secrets; print(secrets.token_urlsafe(12))'
  fi
}

# Fetch the app tarball into the CT and copy it into place.
# Robust by design: download to a temp file with retries, verify the gzip
# stream ('unexpected end of file' = truncated download, usually a transient
# network/DNS hiccup), extract into a staging dir and only then copy over
# /opt/proxvpn - a half-downloaded archive can never leave a half-updated
# installation behind. Runs one pct exec; callers keep their own apt/setup.
fetch_app_sources() {
  pct exec "$CT_ID" -- bash -ec '
    set -e
    export LC_ALL=C.UTF-8 LANG=C.UTF-8
    rm -rf /tmp/proxvpn-stage
    mkdir -p /tmp/proxvpn-stage /opt/proxvpn
    ok=0
    for attempt in 1 2 3; do
      if wget -t 2 -T 60 -O /tmp/proxvpn.tar.gz "'"$REPO_TARBALL"'" 2>/tmp/proxvpn-wget.err; then
        if gzip -t /tmp/proxvpn.tar.gz 2>/dev/null; then ok=1; break; fi
        echo "INFO: tarball download truncated/corrupt (attempt $attempt) - retrying" >&2
      else
        echo "INFO: tarball download failed (attempt $attempt): $(tail -n 1 /tmp/proxvpn-wget.err 2>/dev/null) - retrying" >&2
      fi
      sleep 3
    done
    [[ $ok == 1 ]] || {
      echo "ERROR: tarball download failed after 3 attempts: '"$REPO_TARBALL"'" >&2
      tail -n 5 /tmp/proxvpn-wget.err >&2 2>/dev/null || true
      exit 1
    }
    rm -f /tmp/proxvpn-wget.err
    tar -xzf /tmp/proxvpn.tar.gz -C /tmp/proxvpn-stage --strip-components=1
    test -f /tmp/proxvpn-stage/app/backend/main.py || {
      echo "ERROR: app sources incomplete in tarball" >&2; exit 1; }
    test -f /tmp/proxvpn-stage/app/backend/static/index.html || {
      echo "ERROR: bundled frontend (app/backend/static) missing in tarball" >&2; exit 1; }
    # Replace the app tree cleanly (old hashed JS/CSS must not pile up on
    # UPDATE) but keep the Python venv so only requirements are reinstalled.
    find /opt/proxvpn -mindepth 1 -maxdepth 1 ! -name venv -exec rm -rf -- {} +
    cp -a /tmp/proxvpn-stage/. /opt/proxvpn/
    rm -rf /tmp/proxvpn-stage /tmp/proxvpn.tar.gz
  '
}

# Write /etc/proxvpn/auth.json inside the CT. The password travels as an argv
# element (never through stdin or a quoted heredoc), so special characters are
# safe. Runs via bash -ec with $1 = password.
write_auth_file() {
  pct exec "$CT_ID" -- bash -ec '
    set -e
    mkdir -p /etc/proxvpn
    python3 - "$1" <<PYEOF
import json, pathlib, sys
p = pathlib.Path("/etc/proxvpn/auth.json")
tmp = p.with_suffix(".tmp")
tmp.write_text(json.dumps({"password": sys.argv[1], "tokens": {}}))
tmp.chmod(0o600)
tmp.replace(p)
PYEOF
  ' _ "$1"
}

# systemd unit (idempotent; also rewritten on UPDATE)
write_unit() {
  pct exec "$CT_ID" -- bash -ec 'cat > /etc/systemd/system/proxvpn.service <<EOF
[Unit]
Description=ProxVPN Gateway Web UI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/proxvpn/app/backend
Environment=PROXVPN_WEB_PORT='"$WEB_PORT"'
Environment=PROXVPN_NO_IPV6='"$NO_IPV6"'
ExecStart=/opt/proxvpn/venv/bin/uvicorn main:app --host 0.0.0.0 --port '"$WEB_PORT"'
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable proxvpn >/dev/null 2>&1
  systemctl restart proxvpn
'
}

# Firewall: regenerated by the BACKEND from /etc/proxvpn/settings.json
# (same template the Web UI uses - installer and UI can never drift apart).
# settings.json is written first, then "python3 main.py regen" renders and
# applies /etc/nftables.conf (IPv4 + IPv6, kill switch policy, DNS exceptions).
write_settings_file() {
  pct exec "$CT_ID" -- bash -ec '
    set -e
    mkdir -p /etc/proxvpn
    python3 - "$1" "$2" "$3" "$4" "$5" "$6" <<PYEOF
import json, pathlib, sys
p = pathlib.Path("/etc/proxvpn/settings.json")
existing = {}
try:
    existing = json.loads(p.read_text())
    if not isinstance(existing, dict): existing = {}
except Exception:
    existing = {}
dns_arg = [x.strip() for x in sys.argv[2].split(",") if x.strip()]
ks_default = sys.argv[1] == "1"
wd_default = sys.argv[4] == "1"
# Preserve UI-tuned values on UPDATE; an explicitly passed env value
# (KILL_SWITCH=0/1, WATCHDOG=0/1, DNS_SERVERS, ALLOW_CIDR) wins.
st = {
    "killswitch": ks_default if sys.argv[5] == "1" else existing.get("killswitch", ks_default),
    "dns_servers": dns_arg or existing.get("dns_servers", []),
    "allow_cidr": sys.argv[3] or existing.get("allow_cidr", ""),
    "watchdog": wd_default if sys.argv[6] == "1" else existing.get("watchdog", wd_default),
}
tmp = p.with_suffix(".tmp")
tmp.write_text(json.dumps(st, indent=2))
tmp.chmod(0o600)
tmp.replace(p)
PYEOF
  ' _ "$([[ "$KILL_SWITCH" == "0" ]] && echo 0 || echo 1)" "$DNS_SERVERS" "$ALLOW_CIDR" "$([[ "$WATCHDOG" == "0" ]] && echo 0 || echo 1)" "$KILL_SWITCH_ENV_SET" "$WATCHDOG_ENV_SET"
}

# settings.json bootstrap: create when missing (v1/v2 upgrades) or when the
# user passes DNS_SERVERS/ALLOW_CIDR explicitly; otherwise keep UI-tuned values.
ensure_settings() {
  local EXISTS=1
  pct exec "$CT_ID" -- test -f /etc/proxvpn/settings.json >/dev/null 2>&1 || EXISTS=0
  if [[ $EXISTS == 0 || -n "$DNS_SERVERS" || -n "$ALLOW_CIDR" || "$KILL_SWITCH_ENV_SET" == "1" || "$WATCHDOG_ENV_SET" == "1" ]]; then
    write_settings_file
    NEW_SETTINGS=1
  fi
}

write_killswitch() {
  msg_info "Generating nftables kill switch from settings (backend template)"
  local RC=0 REGEN_OUT
  REGEN_OUT=$(pct exec "$CT_ID" -- env PROXVPN_NO_IPV6="$NO_IPV6" /opt/proxvpn/venv/bin/python /opt/proxvpn/app/backend/main.py regen) || RC=$?
  if [[ $RC -ne 0 ]] || [[ "$REGEN_OUT" != *'"ok": true'* ]]; then
    msg_error "nftables regen failed inside the CT:"
    echo "$REGEN_OUT" | sed 's/^/    /'
    exit 1
  fi
  pct exec "$CT_ID" -- bash -ec '
    systemctl enable nftables >/dev/null 2>&1 || true
    printf "net.ipv4.ip_forward=1\n" > /etc/sysctl.d/99-proxvpn.conf
    sysctl -p /etc/sysctl.d/99-proxvpn.conf >/dev/null
  '
  if [[ "$NO_IPV6" == "1" ]]; then
    msg_ok "Kill switch applied: IPv4 forwarding policy + DNS exceptions (IPv6 skipped, NO_IPV6=1)"
  else
    msg_ok "Kill switch applied: IPv4 + IPv6 forwarding policy + DNS exceptions from settings"
  fi
}

# ----------------------- OPTIONAL DEDICATED VPN-LAN (Variante B) -----------------------
# VPN_LAN=1 gives the CT a second interface eth1 on LAN2_BRIDGE and runs a
# DHCP server (dnsmasq, DHCP-only) on it. Clients on that switch get the CT as
# gateway and public DNS; all forwarded traffic is forced through proton by
# the nftables kill switch (no LAN1/Proxmox access, no leak when tunnel down).
prepare_lan2() {
  [[ "$VPN_LAN" == "1" ]] || return 0
  local META
  META=$(python3 - "$LAN2_IP" "$LAN2_DHCP_START" "$LAN2_DHCP_END" "$LAN2_DNS" 2>&1 <<'LAN2PY'
import ipaddress, sys
try:
    iface = ipaddress.ip_interface(sys.argv[1])
except ValueError as e:
    raise SystemExit(f"ERROR: LAN2_IP invalid: {e}")
net = iface.network
if net.version != 4:
    raise SystemExit("ERROR: LAN2_IP must be IPv4")
if net.prefixlen < 16:
    raise SystemExit("ERROR: LAN2 subnet too large (use /16 to /29)")
hosts = list(net.hosts())
if iface.ip not in hosts:
    raise SystemExit("ERROR: LAN2_IP is not a usable host address in its subnet")
if len(hosts) < 4:
    raise SystemExit("ERROR: LAN2 subnet too small")
def pick(arg, default):
    if not arg:
        return default
    try:
        ip = ipaddress.ip_address(arg)
    except ValueError:
        raise SystemExit(f"ERROR: invalid DHCP address {arg}")
    if ip not in hosts:
        raise SystemExit(f"ERROR: DHCP address {arg} is not in {net}")
    return ip
start = pick(sys.argv[2], hosts[min(99, len(hosts) // 2)])
end = pick(sys.argv[3], hosts[min(199, len(hosts) - 1)])
if int(start) > int(end):
    raise SystemExit("ERROR: LAN2_DHCP_START > LAN2_DHCP_END")
if start == iface.ip or end == iface.ip:
    raise SystemExit("ERROR: DHCP range must not include LAN2_IP")
dns = [x.strip() for x in sys.argv[4].split(",") if x.strip()]
if not dns:
    raise SystemExit("ERROR: LAN2_DNS is empty")
for item in dns:
    try:
        parsed = ipaddress.ip_address(item)
    except ValueError:
        raise SystemExit(f"ERROR: invalid DNS address {item}")
    if parsed.version != 4:
        raise SystemExit(f"ERROR: LAN2_DNS must be IPv4: {item}")
print(f"LAN2_CIDR={net}")
print(f"LAN2_GATEWAY={iface.ip}")
print(f"LAN2_NETMASK={net.netmask}")
print(f"LAN2_DHCP_START={start}")
print(f"LAN2_DHCP_END={end}")
print("LAN2_DNS_NORM=" + ",".join(dns))
LAN2PY
) || { msg_error "VPN-LAN config invalid: ${META}"; exit 1; }
  eval "$META"
}

lan2_bridge_exists() {
  local NODE="$1"
  if pvesh get "/nodes/${NODE}/network" --output-format json 2>/dev/null | python3 -c 'import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if any(str(n.get("iface")) == sys.argv[1] for n in data) else 1)' "$LAN2_BRIDGE"; then
    return 0
  fi
  ip link show dev "$LAN2_BRIDGE" >/dev/null 2>&1
}

ensure_lan2_bridge() {
  [[ "$VPN_LAN" == "1" ]] || return 0
  local NODE
  NODE=$(hostname -s)
  if lan2_bridge_exists "$NODE"; then
    msg_ok "VPN-LAN bridge ${LAN2_BRIDGE} available"
    return 0
  fi
  if [[ -z "$LAN2_PORT" ]]; then
    msg_error "VPN_LAN=1: bridge ${LAN2_BRIDGE} does not exist."
    msg_info "Create a Linux Bridge ${LAN2_BRIDGE} in the Proxmox UI (Network -> Create -> Linux Bridge) on your second NIC/VLAN,"
    msg_info "or pass LAN2_PORT=<physical-port> so the installer creates ${LAN2_BRIDGE} automatically."
    exit 1
  fi
  if ! ip link show dev "$LAN2_PORT" >/dev/null 2>&1; then
    msg_error "LAN2_PORT=${LAN2_PORT} not found on host. Available: $(ls /sys/class/net | tr '\n' ' ')"
    exit 1
  fi
  if [[ -e "/sys/class/net/${LAN2_PORT}/master" ]]; then
    msg_error "LAN2_PORT=${LAN2_PORT} is already part of bridge $(basename "$(readlink "/sys/class/net/${LAN2_PORT}/master")") - use a free port."
    exit 1
  fi
  if ! command -v ifreload >/dev/null 2>&1; then
    msg_error "ifreload not found - create bridge ${LAN2_BRIDGE} in the Proxmox UI and re-run."
    exit 1
  fi
  msg_info "Creating Proxmox bridge ${LAN2_BRIDGE} with port ${LAN2_PORT}"
  pvesh create "/nodes/${NODE}/network" --iface "$LAN2_BRIDGE" --type bridge --bridge_ports "$LAN2_PORT" --autostart 1 >/dev/null \
    || { msg_error "Could not create bridge ${LAN2_BRIDGE} via Proxmox API."; exit 1; }
  pvesh set "/nodes/${NODE}/network" >/dev/null || { msg_error "Could not reload Proxmox network configuration."; exit 1; }
  local _i
  for _i in $(seq 1 15); do
    if ip link show dev "$LAN2_BRIDGE" >/dev/null 2>&1; then
      msg_ok "Bridge ${LAN2_BRIDGE} (port ${LAN2_PORT}) created"
      return 0
    fi
    sleep 1
  done
  msg_error "Bridge ${LAN2_BRIDGE} did not become active - check Proxmox Network config."
  exit 1
}

ensure_lan2_iface() {
  [[ "$VPN_LAN" == "1" ]] || return 0
  local DESIRED CURRENT
  DESIRED="name=eth1,bridge=${LAN2_BRIDGE},ip=${LAN2_IP}"
  CURRENT=$(pct config "$CT_ID" 2>/dev/null | awk '/^net1:/{sub(/^net1:[[:space:]]*/, ""); print; exit}' || true)
  if [[ -n "$CURRENT" && "$CURRENT" == *"name=eth1"* && "$CURRENT" == *"bridge=${LAN2_BRIDGE}"* && "$CURRENT" == *"ip=${LAN2_IP}"* ]]; then
    return 0
  fi
  msg_info "VPN-LAN: configuring eth1 (${LAN2_IP} on ${LAN2_BRIDGE}) - one CT restart follows"
  pct set "$CT_ID" --net1 "$DESIRED" >/dev/null
  pct reboot "$CT_ID" >/dev/null 2>&1 || { pct stop "$CT_ID" >/dev/null 2>&1 || true; pct start "$CT_ID" >/dev/null; }
  if ! wait_ct_up; then
    msg_error "CT ${CT_ID} did not come back after adding VPN-LAN interface net1"
    exit 1
  fi
  wait_ct_network || true
  msg_ok "VPN-LAN interface eth1 configured (${LAN2_IP})"
}

write_lan2_config() {
  [[ "$VPN_LAN" == "1" ]] || return 0
  msg_info "Configuring VPN-LAN DHCP on eth1 (${LAN2_CIDR})"
  pct exec "$CT_ID" -- bash -ec '
    set -e
    mkdir -p /etc/proxvpn
    python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" <<"LAN2CONF"
import json, pathlib, sys
iface, cidr, gw, netmask, dns_csv, start, end, bridge = sys.argv[1:9]
dns = [x.strip() for x in dns_csv.split(",") if x.strip()]
lan2 = {
    "enabled": True,
    "interface": iface,
    "cidr": cidr,
    "gateway": gw,
    "netmask": netmask,
    "dns": dns,
    "dhcp_start": start,
    "dhcp_end": end,
    "bridge": bridge,
}
p = pathlib.Path("/etc/proxvpn/lan2.json")
p.write_text(json.dumps(lan2, indent=2))
p.chmod(0o600)
dnsmasq = f"""# ProxVPN dedicated VPN-LAN DHCP (eth1). DHCP only: DNS is handed to the
# clients and flows through the tunnel; the kill switch drops it if the tunnel is down.
port=0
interface={iface}
bind-interfaces
dhcp-range={start},{end},{netmask},12h
dhcp-option=option:router,{gw}
dhcp-option=option:dns-server,{dns_csv}
dhcp-authoritative
log-facility=-
"""
pathlib.Path("/etc/proxvpn/dnsmasq-lan2.conf").write_text(dnsmasq)
unit = f"""[Unit]
Description=ProxVPN DHCP server for dedicated VPN LAN ({iface})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=/usr/bin/timeout 15 /bin/sh -c "until ip -4 addr show dev {iface} | grep -q inet; do sleep 1; done"
ExecStart=/usr/sbin/dnsmasq --conf-file=/etc/proxvpn/dnsmasq-lan2.conf --keep-in-foreground
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
"""
pathlib.Path("/etc/systemd/system/proxvpn-dhcp.service").write_text(unit)
LAN2CONF
    systemctl daemon-reload
    systemctl enable proxvpn-dhcp.service >/dev/null 2>&1 || true
    systemctl restart proxvpn-dhcp.service
  ' _ eth1 "$LAN2_CIDR" "$LAN2_GATEWAY" "$LAN2_NETMASK" "$LAN2_DNS_NORM" "$LAN2_DHCP_START" "$LAN2_DHCP_END" "$LAN2_BRIDGE"
  if ! pct exec "$CT_ID" -- bash -ec 'systemctl is-active proxvpn-dhcp.service >/dev/null && ip -4 addr show dev eth1 | grep -q "inet "'; then
    msg_error "VPN-LAN DHCP service did not start - log:"
    pct exec "$CT_ID" -- journalctl -u proxvpn-dhcp.service -b --no-pager -n 30 2>&1 | tail -n 30 || true
    exit 1
  fi
  LAN2_ACTIVE=1
  msg_ok "VPN-LAN ready: eth1 ${LAN2_GATEWAY} (${LAN2_CIDR}), DHCP ${LAN2_DHCP_START}-${LAN2_DHCP_END}, DNS ${LAN2_DNS_NORM}"
}

write_watchdog() {
  local WD="1"
  WD=$(pct exec "$CT_ID" -- /opt/proxvpn/venv/bin/python -c 'import json; print("1" if json.load(open("/etc/proxvpn/settings.json")).get("watchdog", True) else "0")' 2>/dev/null || echo 1)
  [[ "$WD" == "0" || "$WD" == "1" ]] || WD=1
  WATCHDOG_ACTIVE="$WD"
  pct exec "$CT_ID" -- bash -ec 'cat > /etc/systemd/system/proxvpn-watchdog.service <<EOF
[Unit]
Description=ProxVPN tunnel watchdog (restarts stale WireGuard handshake)
After=network-online.target wg-quick@proton.service

[Service]
Type=oneshot
ExecStart=/opt/proxvpn/venv/bin/python /opt/proxvpn/app/backend/watchdog.py
EOF
cat > /etc/systemd/system/proxvpn-watchdog.timer <<EOF
[Unit]
Description=Run the ProxVPN tunnel watchdog every minute

[Timer]
OnBootSec=90
OnUnitActiveSec=60

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  if [[ "$1" == "1" ]]; then
    systemctl enable proxvpn-watchdog.timer >/dev/null 2>&1
    systemctl restart proxvpn-watchdog.timer >/dev/null 2>&1
  else
    systemctl disable --now proxvpn-watchdog.timer >/dev/null 2>&1 || true
  fi
' _ "$WD"
  if [[ "$WD" == "1" ]]; then
    msg_ok "Tunnel watchdog armed (restarts tunnel when handshake is stale >180 s)"
  else
    msg_info "Tunnel watchdog disabled (watchdog=false in settings; enable it in the Web UI)"
  fi
}

# PVE's LXC pre-start hook rewrites /etc/resolv.conf with the host DNS
# servers on EVERY container start. In a container without systemd-resolved
# that leaves a plain file with (often unreachable) host DNS and destroys the
# resolvconf symlink, so DHCP DNS and wg-quick's "DNS = 10.2.0.1" are ignored.
# This unit runs early on boot and restores the symlink; we also start it
# immediately so an UPDATE fixes the running container without a reboot.
write_resolvfix() {
  pct exec "$CT_ID" -- bash -ec 'cat > /usr/local/sbin/proxvpn-resolvfix <<"EOF"
#!/bin/sh
if [ -x /sbin/resolvconf ]; then
  if [ ! -L /etc/resolv.conf ] || [ "$(readlink /etc/resolv.conf)" != "../run/resolvconf/resolv.conf" ]; then
    rm -f /etc/resolv.conf
    ln -s ../run/resolvconf/resolv.conf /etc/resolv.conf
  fi
  /sbin/resolvconf -u >/dev/null 2>&1 || true
fi
EOF
chmod 755 /usr/local/sbin/proxvpn-resolvfix
cat > /etc/systemd/system/proxvpn-resolvfix.service <<"EOF"
[Unit]
Description=ProxVPN: keep /etc/resolv.conf managed by resolvconf
After=local-fs.target
Before=network-online.target wg-quick@proton.service proxvpn.service
DefaultDependencies=no

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/proxvpn-resolvfix
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable proxvpn-resolvfix.service >/dev/null 2>&1 || true
systemctl start proxvpn-resolvfix.service >/dev/null 2>&1 || true
'
  msg_ok "DNS resolver guard active (/etc/resolv.conf survives PVE start hook)"
}

# Install packages inside the CT with retries: right after first boot DHCP
# and DNS can take a moment, and a single failed 'apt-get update' used to
# abort the whole installation. $1 = space separated package list.
# --no-install-recommends + wireguard-tools are intentional: the 'wireguard'
# metapackage depends on wireguard-modules and pulls a full linux-image into
# the LXC (1.3 GB, depmod hangs on slow storage); python3-pip Recommends
# would drag in gcc/build-essential. The kernel module comes from the host.
apt_install() {
  pct exec "$CT_ID" -- bash -ec '
    set -e
    export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 LANG=C.UTF-8
    read -r -a pkgs <<< "$1"
    ok=0
    dns_snapshot=""
    if [[ -r /etc/resolv.conf ]]; then
      dns_snapshot=$(grep -E "^(nameserver|search|domain)[[:space:]]" /etc/resolv.conf || true)
    fi
    # A previously installed resolvconf can leave resolv.conf stale/empty
    # (LXC without systemd-resolved), and the PVE pre-start hook may have
    # replaced the symlink with a plain host-DNS file. Heal it before apt.
    if ! getent hosts deb.debian.org >/dev/null 2>&1 && command -v resolvconf >/dev/null 2>&1; then
      if [ ! -L /etc/resolv.conf ] && [ -e /run/resolvconf/resolv.conf ]; then
        rm -f /etc/resolv.conf
        ln -s ../run/resolvconf/resolv.conf /etc/resolv.conf
      fi
      resolvconf -u >/dev/null 2>&1 || true
    fi
    ok=0
    for attempt in 1 2 3 4 5; do
      if apt-get update -qq && apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >/dev/null; then ok=1; break; fi
      echo "INFO: apt-get failed (attempt $attempt) - retrying (network/DNS may still be coming up)" >&2
      sleep 4
    done
    [[ $ok == 1 ]] || { echo "ERROR: apt-get update/install failed after 5 attempts - check CT network/DNS" >&2; exit 1; }
    # The Debian resolvconf package replaces /etc/resolv.conf with a symlink
    # during install. In an LXC without systemd-resolved the generated file
    # can stay empty until a DHCP hook fires - that killed DNS for the app
    # download and WireGuard endpoint resolution. Enforce the symlink,
    # regenerate it right away and fall back to the pre-install nameservers
    # if necessary.
    if command -v resolvconf >/dev/null 2>&1; then
      if [ ! -L /etc/resolv.conf ]; then
        rm -f /etc/resolv.conf
        ln -s ../run/resolvconf/resolv.conf /etc/resolv.conf
      fi
      resolvconf -u >/dev/null 2>&1 || true
    fi
    if ! getent hosts deb.debian.org >/dev/null 2>&1 && [[ -n "$dns_snapshot" ]] && command -v resolvconf >/dev/null 2>&1; then
      mkdir -p /etc/resolvconf/resolv.conf.d
      printf "%s\n" "$dns_snapshot" > /etc/resolvconf/resolv.conf.d/base
      resolvconf -u >/dev/null 2>&1 || true
    fi
    if ! getent hosts deb.debian.org >/dev/null 2>&1; then
      echo "ERROR: DNS resolution still broken after package install (/etc/resolv.conf):" >&2
      cat /etc/resolv.conf >&2 || true
      exit 1
    fi
  ' _ "$1"
}

wait_ct_network() {
  local _i
  for _i in $(seq 1 30); do
    if pct exec "$CT_ID" -- bash -ec 'ip -4 route show default 2>/dev/null | grep -q . && getent hosts deb.debian.org >/dev/null 2>&1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

verify_service() {
  local _i
  for _i in $(seq 1 10); do
    if pct exec "$CT_ID" -- bash -ec "systemctl is-active proxvpn >/dev/null && curl -fsS -m 10 http://localhost:${WEB_PORT}/api/health >/dev/null" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Inside-CT health can pass while the UI is still unreachable from the LAN
# (wrong IP after a restart, bridge/firewall issue). Probe from the host
# itself and warn loudly - never silently succeed with a dead UI.
warn_if_unreachable_from_host() {
  local IP
  IP=$(pct exec "$CT_ID" -- hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n "$IP" ]] || return 0
  if ! wget -qT 5 -O /dev/null "http://${IP}:${WEB_PORT}/api/health" 2>/dev/null; then
    msg_error "Web UI inside CT ok, but NOT reachable from the host at http://${IP}:${WEB_PORT}"
    msg_error "Check CT networking/bridge/firewall - and open EXACTLY this IP in the browser"
  else
    msg_ok "Web UI also reachable from host (${IP}:${WEB_PORT})"
  fi
}

# WireGuard needs /dev/net/tun inside the (unprivileged) LXC. Without the
# cgroup allow + bind mount in the LXC config, wg-quick up can never create
# the interface - 'wg show' fails with 'No such device' and the UI shows
# 'disconnected' no matter which config is saved. Append the two lines to
# the host-side LXC config (idempotent); they take effect at CT start.
ensure_tun_conf() {
  local CONF="/etc/pve/lxc/${CT_ID}.conf"
  [[ -f "$CONF" ]] || return 0
  grep -q '10:200' "$CONF" || printf '\nlxc.cgroup2.devices.allow: c 10:200 rwm\n' >> "$CONF"
  grep -q '/dev/net/tun' "$CONF" || printf 'lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file\n' >> "$CONF"
}

# Undo ensure_tun_conf (used when the passthrough lines keep a CT from
# starting on a given PVE version - a dead CT is worse than a missing TUN).
remove_tun_conf_lines() {
  local CONF="/etc/pve/lxc/${CT_ID}.conf"
  [[ -f "$CONF" ]] || return 0
  sed -i '/c 10:200/d; /\/dev\/net\/tun/d' "$CONF"
}

wait_ct_up() {
  local _i
  for _i in $(seq 1 30); do
    if pct exec "$CT_ID" -- true >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}

# UPDATE path (CT already running): if the TUN device is missing, add the
# passthrough lines and restart the CT once so they take effect.
ensure_tun_device() {
  if pct exec "$CT_ID" -- test -e /dev/net/tun >/dev/null 2>&1; then
    return 0
  fi
  msg_info "/dev/net/tun missing in CT - adding LXC TUN passthrough (one CT restart follows)"
  ensure_tun_conf
  pct restart "$CT_ID" >/dev/null 2>&1 || { pct stop "$CT_ID" >/dev/null 2>&1 || true; pct start "$CT_ID" >/dev/null; }
  if wait_ct_up; then
    msg_ok "TUN device passthrough active (WireGuard can now create its interface)"
    return 0
  fi
  # The passthrough lines keep this PVE version from starting the CT.
  # Roll them back and bring the CT up again - a running CT without TUN
  # (diagnose will flag it) is far better than a dead container.
  msg_error "CT ${CT_ID} did not come back with TUN passthrough - rolling its lines back out and restarting again"
  pct stop "$CT_ID" >/dev/null 2>&1 || true
  remove_tun_conf_lines
  pct start "$CT_ID" >/dev/null
  if wait_ct_up; then
    msg_ok "CT recovered (without TUN passthrough - the UI Diagnose will show this)"
  else
    msg_error "CT ${CT_ID} still not reachable - check 'pct status ${CT_ID}' and 'pct start ${CT_ID}'"
    exit 1
  fi
}

# Final summary box (install + update share it, so the run always ends the
# same way: URL, password, next steps - nothing gets lost in log noise).
print_summary() {
  local MODE="$1"
  CT_IP=$(pct exec "$CT_ID" -- hostname -I | awk '{print $1}')
  local LINE="━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo
  echo -e "  ${GN}${LINE}${CL}"
  if [[ "$MODE" == "UPDATE" ]]; then
    echo -e "  ${GN}✓ Update complete${CL}  ·  CT ${CT_ID} (${CT_NAME})"
  else
    echo -e "  ${GN}✓ Install complete${CL}  ·  CT ${CT_ID} (${CT_NAME})"
  fi
  echo -e "  ${LINE}"
  echo -e "  ${GN}Web UI:${CL}     http://${CT_IP}:${WEB_PORT}"
  if [[ "${NEW_PW:-0}" == "1" ]]; then
    echo -e "  ${GN}Password:${CL}   ${UI_PW}   ${YW}(save it now!)${CL}"
  else
    echo -e "  ${GN}Password:${CL}   unchanged — CT /etc/proxvpn/auth.json"
  fi
  echo -e "  ${LINE}"
  echo -e "  ${YW}Next steps:${CL}"
  echo "    1. Open the Web UI → card 'WireGuard-Setup' → paste your ProtonVPN"
  echo "       WireGuard config (.conf, UDP 1194/51820 — not 443) → Save."
  echo "       The tunnel starts automatically after saving."
  echo "    2. Check the Tunnel tile is green, then 'Test' — the public IP" 
  echo "       must be a Proton IP. If not: 'Diagnose' button shows the cause."
  if [[ "${LAN2_ACTIVE:-0}" == "1" ]]; then
    echo "    3. VPN-LAN (${LAN2_BRIDGE} -> eth1): connect the VPN switch/devices there."
    echo "       They receive IP + gateway ${LAN2_GATEWAY} + DNS ${LAN2_DNS_NORM} via DHCP."
    echo "       Only VPN traffic is allowed; the Web UI stays reachable on LAN1 only."
  else
    echo "    3. Point clients to ${CT_IP} as default gateway (or add a static"
    echo "       route on your router). The built-in 'Anleitung' card in the UI"
    echo "       explains clients, AdGuard/Pi-hole and troubleshooting step by step."
  fi
  [[ "${NEW_SETTINGS:-0}" == "1" ]] && echo "  Settings written (/etc/proxvpn/settings.json) — editable in the Web UI."
  if [[ "${WATCHDOG_ACTIVE:-1}" == "1" ]]; then
    echo "  Tunnel auto-reconnects after reboot (wg-quick@${WG_IF} + watchdog)."
  else
    echo "  Tunnel auto-reconnects after reboot (wg-quick@${WG_IF}); watchdog disabled."
  fi
  if [[ "${LAN2_ACTIVE:-0}" == "1" ]]; then
    echo "  VPN-LAN active: eth1 ${LAN2_GATEWAY} on ${LAN2_BRIDGE}, DHCP ${LAN2_DHCP_START}-${LAN2_DHCP_END}."
  fi
  [[ -n "$ALLOW_CIDR" ]] && echo "  Forwarding restricted to ${ALLOW_CIDR} (ALLOW_CIDR)."
  [[ -n "$DNS_SERVERS" ]] && echo "  DNS bypass for: ${DNS_SERVERS} (AdGuard/Pi-hole — see guide)."
  echo -e "  ${GN}${LINE}${CL}"
  echo
}

# ----------------------- PRECHECKS -----------------------
if [[ $EUID -ne 0 ]]; then
  msg_error "This script must run as root on the Proxmox host."
  exit 1
fi
for cmd in pct pvesh pveam wget; do
  command -v "$cmd" >/dev/null 2>&1 || { msg_error "Command '$cmd' not found - is this a Proxmox host?"; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { msg_error "python3 not found on the host (needed for password generation)."; exit 1; }
header_info
prepare_lan2

# ----------------------- UPDATE MODE -----------------------
if [[ "$UPDATE" == "1" ]]; then
  CT_ID=$(find_ct)
  [[ -n "$CT_ID" ]] || { msg_error "UPDATE=1 but no container named '${CT_NAME}' exists."; exit 1; }
  msg_info "UPDATE: refreshing ${APP} inside existing CT ${CT_ID}"
  ensure_lan2_bridge

  UPDATE_PKGS="curl wget ca-certificates python3 python3-venv wireguard-tools nftables python3-pip resolvconf"
  if [[ "$VPN_LAN" == "1" ]] || pct exec "$CT_ID" -- test -f /etc/proxvpn/lan2.json >/dev/null 2>&1; then
    UPDATE_PKGS="${UPDATE_PKGS} dnsmasq-base"
  fi
  apt_install "$UPDATE_PKGS"

  msg_info "Fetching updated ${APP} sources (with download retry)"
  fetch_app_sources
  msg_ok "App sources refreshed in /opt/proxvpn"
  pct exec "$CT_ID" -- bash -ec '
    python3 -m venv /opt/proxvpn/venv
    /opt/proxvpn/venv/bin/pip install --quiet -r /opt/proxvpn/app/backend/requirements.txt
  '

  # Kill switch + unit are ours to manage: refresh both so an older install
  # (v1 = no IPv6 rules, no auth) ends up on the same state as a fresh install.
  ensure_settings
  write_resolvfix
  write_unit
  write_watchdog
  ensure_tun_device
  ensure_lan2_iface
  write_lan2_config
  write_killswitch

  # Auth bootstrap: keep an existing password, create one if the container
  # predates auth (otherwise the new backend would run with the UI wide open).
  if [[ -n "${WEB_PASSWORD:-}" ]] || ! pct exec "$CT_ID" -- test -f /etc/proxvpn/auth.json 2>/dev/null; then
    UI_PW=$(gen_password)
    write_auth_file "$UI_PW"
    NEW_PW=1
  fi

  if verify_service; then
    warn_if_unreachable_from_host
    print_summary UPDATE
    exit 0
  fi
  msg_error "Update verification failed - service log:"
  pct exec "$CT_ID" -- journalctl -u proxvpn --no-pager -n 60 || true
  exit 1
fi

# ----------------------- CT-ID -----------------------
if [[ "$CT_ID" == "auto" ]]; then
  CT_ID=$(pvesh get /cluster/nextid)
  msg_info "Next free CT-ID: ${CT_ID}"
elif pct status "$CT_ID" >/dev/null 2>&1; then
  msg_error "CT ${CT_ID} already exists. Remove it or set CT_ID=<free-id>."
  exit 1
fi

# ----------------------- EXISTING CONTAINER -----------------------
# Idempotency: a container with this name may already exist from a previous run.
EXISTING_CT_ID=$(find_ct)
if [[ -n "$EXISTING_CT_ID" ]]; then
  if [[ "$REINSTALL" == "1" ]]; then
    msg_info "REINSTALL=1: removing existing CT ${EXISTING_CT_ID} (${CT_NAME})"
    pct stop "$EXISTING_CT_ID" >/dev/null 2>&1 || true
    pct destroy "$EXISTING_CT_ID" --purge >/dev/null
    msg_ok "Old container removed"
  else
    msg_error "A container named '${CT_NAME}' already exists (CT ${EXISTING_CT_ID})."
    msg_info "Update it in place (keeps tunnel config + password):"
    msg_info "  UPDATE=1 bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/${APP}.sh)\""
    msg_info "Or remove and rebuild: REINSTALL=1 ..."
    exit 1
  fi
fi

# ----------------------- OPTIONAL VPN-LAN BRIDGE -----------------------
ensure_lan2_bridge

# ----------------------- STORAGE -----------------------
msg_info "Detecting storage"
# template storage: first storage with template content type
TEMPLATE_STORAGE=$(pvesh get /storage --output-format json 2>/dev/null \
  | python3 -c 'import json,sys
for s in json.load(sys.stdin):
    if "template" in s.get("content", []): print(s["storage"]); break' 2>/dev/null || true)
[[ -n "$TEMPLATE_STORAGE" ]] || TEMPLATE_STORAGE="local"

# rootfs storage: first lvmthin or lvm storage, else local-lvm
if [[ "$ROOTFS_STORAGE" == "auto" ]]; then
  ROOTFS_STORAGE=$(pvesh get /storage --output-format json 2>/dev/null \
    | python3 -c 'import json,sys
for s in json.load(sys.stdin):
    if s.get("type") in ("lvmthin", "lvm") and "rootdir" in s.get("content", []): print(s["storage"]); break' 2>/dev/null || true)
  [[ -n "$ROOTFS_STORAGE" ]] || ROOTFS_STORAGE="local-lvm"
fi
msg_ok "Storages: templates=${TEMPLATE_STORAGE}, rootfs=${ROOTFS_STORAGE}"

# ----------------------- TEMPLATE (pick latest debian-12 automatically) -----------------------
msg_info "Selecting a Debian 12 template"
pveam update >/dev/null 2>&1 || true
# NOTE: 'grep' returns exit code 1 when nothing matches, which is expected when
# the template is not downloaded yet. '|| true' keeps pipefail from aborting.
TEMPLATE=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $2}' | grep '^debian-12-standard' | sort -V | tail -n1 || true)
if [[ -z "$TEMPLATE" ]]; then
  # 'pveam available' output is single-column (" debian-12-standard_..."), so $1, not $2
  TEMPLATE=$(pveam available 2>/dev/null | grep -o 'debian-12-standard[^ ]*' | sort -V | tail -n1 || true)
  if [[ -n "$TEMPLATE" ]]; then
    msg_info "Downloading template ${TEMPLATE}..."
    pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null
  fi
fi
[[ -n "$TEMPLATE" ]] || { msg_error "No debian-12-standard template found."; exit 1; }
msg_ok "Template ready (${TEMPLATE_STORAGE}/${TEMPLATE})"

# ----------------------- CREATE CT -----------------------
msg_info "Creating LXC ${CT_ID} (${CORES} vCPU, ${RAM} MiB RAM, ${DISK} GiB disk)"
NET_STRING="name=eth0,bridge=${BRIDGE},ip=dhcp"
[[ -n "$VLAN" ]] && NET_STRING="${NET_STRING},tag=${VLAN}"
PCT_NET_ARGS=(--net0 "$NET_STRING")
if [[ "$VPN_LAN" == "1" ]]; then
  PCT_NET_ARGS+=(--net1 "name=eth1,bridge=${LAN2_BRIDGE},ip=${LAN2_IP}")
fi
# NOTE: 'STORAGE:SIZE' lets pct create a fresh volume (e.g. vm-<id>-disk-0).
# 'STORAGE:rootfs,size=...' would reference a non-existent existing volume
# on lvm/lvmthin storages ("no such logical volume pve/rootfs").
pct create "$CT_ID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$CT_NAME" \
  --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "${ROOTFS_STORAGE}:${DISK}" \
  "${PCT_NET_ARGS[@]}" \
  --unprivileged 1 --features nesting=1,keyctl=1 \
  --onboot 1 \
  --tags "$TAGS" >/dev/null
msg_ok "Container ${CT_ID} (${CT_NAME}) created"

# WireGuard needs /dev/net/tun: write the passthrough into the LXC config
# BEFORE first start, otherwise wg-quick can never create its interface.
ensure_tun_conf
pct start "$CT_ID" >/dev/null
msg_ok "Container ${CT_ID} (${CT_NAME}) started (TUN passthrough active)"

# Wait for container init (avoid pct exec race right after start)
msg_info "Waiting for container to finish booting"
if ! wait_ct_up; then
  msg_error "CT did not come up with TUN passthrough - rolling those lines back and retrying"
  pct stop "$CT_ID" >/dev/null 2>&1 || true
  remove_tun_conf_lines
  pct start "$CT_ID" >/dev/null
  wait_ct_up || { msg_error "Container did not become reachable within 30s - check 'pct status ${CT_ID}'"; exit 1; }
  msg_info "Continuing without TUN passthrough (the UI Diagnose will flag it)"
fi
if wait_ct_network; then
  msg_ok "Container is up (network + DNS ready)"
else
  msg_info "Container is up (network/DNS not ready yet - apt retries automatically)"
fi

# ----------------------- INSIDE CT: BASE PACKAGES -----------------------
# NOTE: no nodejs/npm - the frontend is prebuilt and shipped in the repo.
# Node in the CT caused CPU spikes on small hosts and is a needless attack surface.
msg_info "Installing base packages inside CT (this can take a few minutes)"
FRESH_PKGS="wireguard-tools nftables python3 python3-venv python3-pip curl wget ca-certificates resolvconf"
if [[ "$VPN_LAN" == "1" ]]; then
  FRESH_PKGS="${FRESH_PKGS} dnsmasq-base"
fi
apt_install "$FRESH_PKGS"
msg_ok "Base packages installed"

# ----------------------- INSIDE CT: APP -----------------------
msg_info "Fetching ${APP} from GitHub (with download retry)"
fetch_app_sources
msg_ok "App sources in place (/opt/proxvpn, frontend prebuilt)"

msg_info "Setting up Python backend (venv + FastAPI)"
pct exec "$CT_ID" -- bash -ec '
  python3 -m venv /opt/proxvpn/venv
  /opt/proxvpn/venv/bin/pip install --quiet -r /opt/proxvpn/app/backend/requirements.txt
'
msg_ok "Backend venv ready"

# ----------------------- WEB UI PASSWORD -----------------------
UI_PW=$(gen_password)
write_auth_file "$UI_PW"
msg_ok "Web UI password set (printed at the end of this install)"

# ----------------------- KILL SWITCH / UNIT / VERIFY -----------------------
ensure_settings
write_resolvfix
msg_info "Installing systemd service (Restart=always, after network-online)"
write_unit
msg_ok "Service proxvpn enabled and started"
write_watchdog
ensure_lan2_iface
write_lan2_config
write_killswitch

msg_info "Verifying installation"
if ! verify_service; then
  msg_error "Verification failed - full service log follows:"
  pct exec "$CT_ID" -- journalctl -u proxvpn --no-pager -n 60 || true
  exit 1
fi
msg_ok "Service active, Web UI responds on port ${WEB_PORT}"
warn_if_unreachable_from_host

NEW_PW=1
print_summary INSTALL