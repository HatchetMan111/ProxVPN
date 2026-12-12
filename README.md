# ProxVPN Gateway 🛡️

Ein schlanker LXC-Container für Proxmox VE, der als **VPN-Gateway** fungiert:
Native **WireGuard**-Verbindung zu **ProtonVPN**, **permanenter nftables-Kill-Switch**
(ohne Tunnel kein weitergeleiteter Traffic, IPv4 **und** IPv6) und eine
**React-Web-UI** zum Verbinden, Trennen und Testen – mit Login.

- Läuft komplett lokal, keine Cloud-Dienste
- Unprivileged LXC (~1 GB RAM, 4 GB Disk, `onboot: 1`, nesting)
- Web UI auf Port **8090** (bindet `0.0.0.0`, **Passwort-Login**, Session-Tokens)
- **Kill Switch per UI schaltbar** (aus = bei getrenntem Tunnel geht LAN-Traffic direkt raus)
- **DNS-Integration (AdGuard / Pi-hole)**: konfigurierte DNS-IPs umgehen den Kill Switch immer –
  der Werbe-/Tracker-Filter bleibt aktiv, auch wenn der Tunnel gerade getrennt ist
- **Gateway-CIDR per UI** einschränkbar (welche Geräte das Gateway nutzen dürfen)
- **Tunnel-Watchdog**: startet den Tunnel neu, wenn der Handshake > 3 Min. stillsteht
- **Traffic-Zähler** pro Regel (Tunnel-Forward, DNS-Forward) direkt in der UI
- systemd-Service mit `Restart=always` nach `network-online.target`
- WireGuard-Interface: `proton` (aus `/etc/wireguard/proton.conf`)
- Tunnel verbindet nach Reboot automatisch neu (`wg-quick@proton`)
- **Kein Node.js im Container** – das Frontend wird vorab gebaut und mitgeliefert
- Die nftables-Config wird zentral vom Backend aus `/etc/proxvpn/settings.json` generiert –
  Installer und Web UI nutzen dieselbe Logik und können nie auseinanderlaufen

## Installation (Einzeiler auf dem Proxmox-Host)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
```

Debug-Installation mit vollem Trace:

```bash
bash -x <(wget -qO- https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)
```

Optionale Variablen vor dem Einzeiler:

| Variable | Default | Bedeutung |
|---|---|---|
| `CT_ID` | nächste freie ID | feste Container-ID |
| `CORES` | 2 | vCPU |
| `RAM` | 1024 | MiB |
| `DISK` | 4 | GiB |
| `BRIDGE` | vmbr0 | Bridge |
| `VLAN` | – | VLAN-Tag (optional) |
| `ROOTFS_STORAGE` | auto | erster lvm-thin, sonst `local-lvm` |
| `ALLOW_CIDR` | – (alle) | nur dieses Subnetz darf das Gateway nutzen (später per UI änderbar) |
| `DNS_SERVERS` | – | kommagetrennte LAN-DNS-IPs (AdGuard/Pi-hole), umgehen den Kill Switch |
| `KILL_SWITCH` | 1 | `0` = Kill Switch ab Installation aus |
| `WATCHDOG` | 1 | `0` = Tunnel-Watchdog deaktivieren |
| `WEB_PASSWORD` | Zufall | Web-UI-Passwort explizit setzen |
| `NO_IPV6` | 0 | `1` = IPv6-Kill-Switch überspringen |
| `UPDATE` | 0 | `1` = bestehenden Container aktualisieren (Config + Passwort bleiben) |
| `REINSTALL` | 0 | `1` = bestehenden Container löschen und neu bauen |

```bash
CT_ID=125 ALLOW_CIDR=192.168.1.0/24 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
```

Das **Web-UI-Passwort** wird am Ende der Installation in einer Summary-Box
ausgegeben (und steht in `/etc/proxvpn/auth.json` im Container, Rechte 600).
Die Box fasst URL, Passwort und die nächsten Schritte zusammen – kein
Scrollen im Log nötig.

## Anleitung in der Web-UI

Die Oberfläche enthält unten eine eingebaute **„📖 Anleitung“-Karte** mit
Schnellstart, Client-Anbindung (Router-DHCP / Einzelgerät / VLAN-Route),
Schritt-für-Schritt-Einbindung von **AdGuard / Pi-hole** und Fehlersuche –
die wichtigsten Schritte stehen also direkt dort, wo man sie braucht.

## Nach der Installation

1. Web UI öffnen: `http://<LXC-IP>:8090` → mit dem Installations-Passwort anmelden
2. Im ProtonVPN-Dashboard eine **WireGuard-Config** herunterladen
   (ProtonVPN → Downloads → WireGuard; dort „Create WireGuard configuration“
   mit **UDP 1194/51820** – Port 443/UDP wird von manchen Proton-Servern nicht
   per Standard-WireGuard unterstützt)
3. In der Web UI unter **Setup** den kompletten Inhalt der `.conf` einfügen →
   speichern (wird validiert, Rechte 600). **Der Tunnel startet danach automatisch.**
4. Kachel „Tunnel“ muss grün sein → **Test** zeigt die öffentliche IP
   **durch den Tunnel** (muss eine Proton-IP sein, nicht deine Heim-IP)

### Tunnel startet nicht?

Erst in der Web UI den Button **„🔍 Diagnose“** drücken – er prüft die ganze
Kette (Config vorhanden → von `wg-quick` akzeptiert → `/dev/net/tun` im LXC →
Interface aktiv → Handshake frisch → Endpoint auflösbar → Auto-Start aktiv →
Default-Route → Kill Switch) und zeigt das `wg-quick@proton`-Log. Die häufigsten
Ursachen:

| Symptom | Ursache | Fix |
|---|---|---|
| Kachel „Tunnel: Getrennt“, Diagnose: TUN fehlt | LXC-Conf ohne TUN-Passthrough (ältere Installation) | Auf dem Host `UPDATE=1` ausführen – trägt `cgroup 10:200` + `mount.entry /dev/net/tun` nach und startet den CT einmal neu |
| Interface aktiv, aber alter/fehlender Handshake | Falscher Server/Port oder UDP blockiert | Proton-Config neu erzeugen (UDP **1194** statt 51820 probieren), ggf. `PersistentKeepalive = 25` in `[Peer]` ergänzen |
| Endpoint nicht auflösbar | CT-DNS kaputt (Hostnamen müssen *vor* dem Tunnelstart via Router-DNS auflösen) | DHCP/DNS des CT prüfen; kein separates `resolvconf`-Gefummel nötig |
| `wg-quick up` schlägt im Log fehl | Config ungültig oder Interface schon da | Log im Diagnose-Ergebnis lesen; sauber neu: „■ Trennen“ → Config erneut speichern |
| Config wird beim Einfügen abgelehnt | Windows-Zeilenenden (CRLF)/BOM, Text vor `[Interface]`, oder `wg-quick strip` stolpert | Behoben: Normalisierung + Block ab `[Interface]` + eigener Parser als Fallback (Keys als 32-Byte-Base64) – die Config wird dann gespeichert, der Tunnel-Start entscheidet |
| `wg-quick up` scheitert an Routen (`rtnetlink: Cannot add`) | Proton-`AllowedIPs` enthält `::/0`, CT hat aber keine globale IPv6 | Behoben: Beim Speichern wird `::/0` auf IPv4-only-CTs automatisch entfernt (Hinweis im Toast) |
| `resolvconf not found` im wg-quick-Log | Paket fehlt (Proton-Config setzt `DNS = …`) | Behoben: `resolvconf` ist in den apt-Listen von Install + Update |

Von Hand auf dem Host debuggen:

```bash
pct exec <CT-ID> -- ls -l /dev/net/tun
pct exec <CT-ID> -- wg show proton
pct exec <CT-ID> -- journalctl -u wg-quick@proton -n 50 --no-pager
```

### Als Gateway nutzen

Der CT ist ein **One-Armed-Gateway**: ein einziges `eth0` an der Bridge, kein
zweites Interface. Forwarding passiert im CT zwischen `eth0` und dem
WireGuard-Interface `proton`. Clients tragen die LXC-IP als Default-Gateway ein,
oder der Router bekommt eine statische Route über den Container (für weitere
Subnetze wie ein zweites VLAN). DNS sollen Clients **direkt** an deinen
AdGuard/Pi-hole schicken – einfach als DNS-Server mitverteilen (z. B. über die
DHCP-Einstellungen des Routers); der Gateway lässt Port 53 zu diesen IPs
immer durch.

Der Kill Switch erlaubt Forwarding **nur** über das WireGuard-Interface, sonst
`policy drop` – für IPv4 und IPv6, per UI abschaltbar:

```text
table inet proxvpn {
  forward: policy drop; accept nur eth0 <-> proton (optional: ip saddr <ALLOW_CIDR>)
  postrouting: masquerade oifname "proton"
}
table inet proxvpn6 { forward: policy drop; postrouting: masquerade oifname "proton" }
```

⚠️ Ohne `ALLOW_CIDR` darf **jedes** Gerät im LAN das Gateway als Default-Gateway
setzen. Wenn das nicht gewünscht ist, `ALLOW_CIDR` beim Installieren angeben.

## Was der „Test“ wirklich prüft

`POST /api/test` fragt mehrere IP-Dienste (ipify, ifconfig.me, icanhazip)
**gebunden an das WireGuard-Interface** ab (`curl --interface proton`).
Eine Antwort kann also nur durch den Tunnel kommen – anders als vorher, wo
`api.ipify.org` einfach per Default-Route abgefragt wurde (Timeout 15 s,
identisches Ergebnis bei up und down). Bei getrenntem Tunnel wird zusätzlich
die **direkte** IP angezeigt, damit klar ist, dass der Kill Switch nur
weitergeleiteten Traffic schützt, nicht den Host selbst.

## Update

```bash
UPDATE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
```

Das aktualisiert App + Backend + Frontend im bestehenden Container und schreibt
auch **Kill Switch und systemd-Unit** neu (z. B. um `ALLOW_CIDR` oder den
IPv6-Kill-Switch nachzuziehen). Die WireGuard-Config bleibt unberührt.

Das Passwort bleibt erhalten. Wurde der Container noch **vor** der Auth-Einführung
installiert (keine `auth.json`), erzeugt das Update ein Passwort und gibt es aus –
sonst liefe die neue Version mit offener UI. Mit `WEB_PASSWORD=...` setzt du das
Passwort beim Update explizit neu. Alternativ von Hand:

```bash
pct exec <CT-ID> -- bash -ec '
  wget -O /tmp/proxvpn.tar.gz https://github.com/HatchetMan111/ProxVPN/archive/refs/heads/main.tar.gz
  gzip -t /tmp/proxvpn.tar.gz && tar -xzf /tmp/proxvpn.tar.gz -C /opt/proxvpn --strip-components=1
  /opt/proxvpn/venv/bin/pip install -q -r /opt/proxvpn/app/backend/requirements.txt
  systemctl restart proxvpn'
```

## Deinstallation

```bash
pct stop <CT-ID> && pct destroy <CT-ID> --purge
```

## Architektur

```
ProxVPN/
├── install/proxvpn.sh            # Proxmox-Host-Installer (Community-Script-Stil)
├── test/harness.sh               # Offline-Harness (gemockte System-Commands, kein Root)
└── app/
    ├── backend/                  # FastAPI (main.py, requirements.txt, systemd-Unit)
    │   └── static/               # gebautes Frontend (committed, wird nicht im CT gebaut)
    └── frontend/                 # React + Vite (Quelle; Build lokal, siehe .gitignore)
```

API-Endpoints:

| Endpoint | Methode | Zweck |
|---|---|---|
| `/api/status` | GET | Tunnel-Status, Kill Switch, Handshake, Transfer |
| `/api/health` | GET | Liveness-Probe (ohne Login erreichbar) |
| `/api/auth` | GET | ob ein Login nötig ist |
| `/api/login` | POST | Passwort → Session-Token (12 h) |
| `/api/logout` | POST | Session-Token verwerfen |
| `/api/connect` | POST | `wg-quick up proton` (idempotent) |
| `/api/disconnect` | POST | `wg-quick down proton` (idempotent) |
| `/api/test` | POST | Public-IP-Test **durch** das Tunnel-Interface |
| `/api/config` | POST | WireGuard-Config speichern (validiert, Auto-Start, Auto-Reconnect) |
| `/api/diagnose` | POST | Tunnel-Kette prüfen (Config, TUN, Handshake, Endpoint, Log) mit konkretem Hinweis |
| `/api/settings` | GET/POST | Kill Switch, DNS-Server, CIDR, Watchdog (baut Firewall neu) |
| `/api/dnstest` | POST | Erreichbarkeitstest der konfigurierten DNS-Server (Port 53) |
| `/api/stats` | GET | Traffic-Zähler aus der Forward-Chain |
| `/api/logs` | GET | letzte Service-Logzeilen |

Fehler werden immer als **komplette Meldungskette** zurückgegeben
(Command, Exit-Code, stdout, stderr) und im Installer auch im `bash -x`-Trace.

## Tests

```bash
bash test/harness.sh     # offline, kein Proxmox, kein Root
```

## Getesteter Ablauf (Referenz)

1. Einzeiler auf dem PVE-Host → CT mit nächster freier ID wird erstellt
2. Installer verifiziert selbst: `systemctl is-active proxvpn` + HTTP-Check auf `/api/health`
3. `pct reboot <CT-ID>` → `onboot: 1` startet den CT, systemd startet die App nach
   `network-online.target`, `wg-quick@proton` bringt den Tunnel automatisch wieder hoch
4. Web UI wieder erreichbar unter `http://<LXC-IP>:8090`, Login mit dem Installations-Passwort

## License

MIT – siehe [LICENSE](LICENSE).