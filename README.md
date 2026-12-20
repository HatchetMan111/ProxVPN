# ProxVPN Gateway 🛡️

Ein schlanker LXC-Container für Proxmox VE, der als **VPN-Gateway** fungiert:
Native **WireGuard**-Verbindung zu **ProtonVPN**, **permanenter nftables-Kill-Switch**
(ohne Tunnel kein weitergeleiteter Traffic, IPv4 **und** IPv6) und eine
**React-Web-UI** zum Verbinden, Trennen und Testen – mit Login.

- Läuft komplett lokal, keine Cloud-Dienste
- Unprivileged LXC (~1 GB RAM, 4 GB Disk, `onboot: 1`, `nesting=1,keyctl=1`)
- **TUN-Passthrough inklusive**: der Installer trägt `cgroup 10:200` und den
  Bind-Mount für `/dev/net/tun` in die LXC-Config ein – vor dem ersten Start
  (und per `UPDATE=1` nachgerüstet, mit automatischem Rollback, falls ein
  PVE-Host den Container damit nicht starten kann)
- **Optional eigenes VPN-LAN (Variante B, `VPN_LAN=1`)**: zweites CT-Interface
  `eth1` an einer eigenen Bridge (`vmbr1`), DHCP-Server (dnsmasq) für das
  VPN-Subnetz, Isolation von LAN1 und Management-UI nur auf LAN1
- Web UI auf Port **8090** (bindet `0.0.0.0`, **Passwort-Login**, Session-Tokens, 12 h gültig)
- **Kill Switch per UI schaltbar** (aus = bei getrenntem Tunnel geht LAN-Traffic direkt raus)
- **DNS-Integration (AdGuard / Pi-hole)**: konfigurierte DNS-IPs umgehen den Kill Switch immer –
  der Werbe-/Tracker-Filter bleibt aktiv, auch wenn der Tunnel gerade getrennt ist
- **Gateway-CIDR per UI** einschränkbar (welche Geräte das Gateway nutzen dürfen)
- **Tunnel-Watchdog** (per UI schaltbar): startet den Tunnel neu, wenn der Handshake > 3 Min. stillsteht
- **Traffic-Zähler** pro Regel (Tunnel-Forward, DNS-Forward) direkt in der UI
- **Eingebaute Anleitung** in der Web-UI (Schnellstart, Clients, AdGuard/Pi-hole, Fehlersuche)
- systemd-Service mit `Restart=always` nach `network-online.target`
- WireGuard-Interface: `proton` (aus `/etc/wireguard/proton.conf`)
- Tunnel verbindet nach Reboot automatisch neu (`wg-quick@proton`)
- **Kein Node.js im Container** – das Frontend wird vorab gebaut und mitgeliefert
- Die nftables-Config wird zentral vom Backend aus `/etc/proxvpn/settings.json` generiert –
  Installer und Web UI nutzen dieselbe Logik und können nie auseinanderlaufen
- **Reboot-sicherer DNS-Guard**: Proxmox' LXC-Pre-Start-Hook überschreibt bei jedem Start
  `/etc/resolv.conf` mit den Host-DNS-Servern. `proxvpn-resolvfix.service` stellt früh beim
  Boot den `resolvconf`-Symlink wieder her, damit DHCP-DNS und `DNS = 10.2.0.1` aus der
  Proton-Config (über den Tunnel) tatsächlich greifen

## Installation (Einzeiler auf dem Proxmox-Host)

Voraussetzungen: Proxmox VE 8/9, Root-Zugang auf dem Host, Internetzugang.
Ein Debian-12-Template wird bei Bedarf automatisch heruntergeladen.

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
| `CT_NAME` | `proxvpn` | Hostname des Containers |
| `CORES` | 2 | vCPU |
| `RAM` | 1024 | MiB |
| `DISK` | 4 | GiB |
| `BRIDGE` | vmbr0 | Bridge |
| `VLAN` | – | VLAN-Tag (optional) |
| `ROOTFS_STORAGE` | auto | erster lvm-thin, sonst `local-lvm` |
| `WEB_PORT` | 8090 | Port der Web-UI im Container |
| `VPN_LAN` | 0 | `1` = eigenes VPN-LAN (Variante B): `eth1` + DHCP + Isolation von LAN1 |
| `LAN2_BRIDGE` | `vmbr1` | Proxmox-Bridge für das VPN-LAN (separate Bridge, nicht `vmbr0`) |
| `LAN2_PORT` | – | physischer Port/VLAN-Interface, falls `LAN2_BRIDGE` noch nicht existiert und der Installer sie anlegen soll |
| `LAN2_IP` | `10.20.0.1/24` | IPv4-Adresse von `eth1` im CT (Subnetz = VPN-LAN) |
| `LAN2_DHCP_START` | `.100` im Subnetz | erste DHCP-Adresse für VPN-LAN-Clients |
| `LAN2_DHCP_END` | `.200` im Subnetz | letzte DHCP-Adresse für VPN-LAN-Clients |
| `LAN2_DNS` | `1.1.1.1,9.9.9.9` | DNS-Server, die VPN-LAN-Clients per DHCP erhalten (gehen durch den Tunnel) |
| `ALLOW_CIDR` | – (alle) | nur dieses Subnetz darf das Gateway nutzen (später per UI änderbar) |
| `DNS_SERVERS` | – | kommagetrennte LAN-DNS-IPs (AdGuard/Pi-hole), umgehen den Kill Switch |
| `KILL_SWITCH` | 1 | `0` = Kill Switch ab Installation aus (überschreibt bei Update die UI-Einstellung) |
| `WATCHDOG` | 1 | `0` = Tunnel-Watchdog deaktivieren (überschreibt bei Update die UI-Einstellung) |
| `WEB_PASSWORD` | Zufall | Web-UI-Passwort explizit setzen |
| `NO_IPV6` | 0 | `1` = IPv6-Kill-Switch überspringen |
| `UPDATE` | 0 | `1` = bestehenden Container aktualisieren (Config + Passwort + UI-Settings bleiben) |
| `REINSTALL` | 0 | `1` = bestehenden Container löschen und neu bauen |

```bash
CT_ID=125 ALLOW_CIDR=192.168.1.0/24 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
```

Variante B (eigenes VPN-LAN) auf einem Host mit zweitem Netzwerkport:

```bash
VPN_LAN=1 LAN2_PORT=enp2s0 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
```

Existiert die Bridge `vmbr1` (mit zweitem Port oder VLAN) bereits in Proxmox,
reicht `VPN_LAN=1` (bzw. `LAN2_BRIDGE=<name>`). Der Installer legt bei Bedarf
`vmbr1` über die Proxmox-Netzwerk-API an, hängt `eth1` mit `LAN2_IP` an die
Bridge, installiert `dnsmasq-base` und startet `proxvpn-dhcp.service`.

Was der Installer macht:

1. erstellt den LXC (Debian 12, unprivileged, `nesting=1,keyctl=1`, `onboot: 1`) mit
   TUN-Passthrough **vor** dem ersten Start
2. wartet auf Container-Init, DHCP und DNS; `apt-get update/install` läuft mit
   automatischen Wiederholungen (frische Container brauchen manchmal ein paar Sekunden)
3. lädt die App-Quellen mit 3 Versuchen + `gzip -t`-Prüfung in ein Staging-Verzeichnis,
   bevor `/opt/proxvpn` aktualisiert wird – ein abgebrochener Download zerstört nichts
4. installiert die Python-Umgebung (FastAPI/uvicorn), setzt Passwort,
   `settings.json`, nftables-Kill-Switch, systemd-Service und Watchdog-Timer
   (im LXC werden nur `wireguard-tools` + `nftables` gebraucht – kein Kernel-Paket;
   das WireGuard-Modul kommt vom Proxmox-Host-Kernel, apt läuft mit `--no-install-recommends`)
5. prüft `systemctl is-active proxvpn` + `/api/health` im Container **und** die
   Erreichbarkeit der UI vom Proxmox-Host aus und gibt eine Summary-Box mit URL,
   Passwort und nächsten Schritten aus

Kann der Container mit TUN-Passthrough nicht starten (hostabhängig), nimmt der
Installer die Passthrough-Zeilen automatisch zurück, startet den CT erneut und
weist auf die fehlende TUN-Fähigkeit hin (die UI-Diagnose zeigt sie an).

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
Default-Route → Kill Switch) und zeigt das `wg-quick@proton`-Log **des aktuellen
Boots**. Die häufigsten Ursachen:

| Symptom | Ursache | Fix |
|---|---|---|
| Kachel „Tunnel: Getrennt“, Diagnose: TUN fehlt | LXC-Conf ohne TUN-Passthrough (ältere Installation) | Auf dem Host `UPDATE=1` ausführen – trägt `cgroup 10:200` + `mount.entry /dev/net/tun` nach und startet den CT einmal neu |
| Interface aktiv, aber alter/fehlender Handshake | Falscher Server/Port oder UDP blockiert | Proton-Config neu erzeugen (UDP **1194** statt 51820 probieren), ggf. `PersistentKeepalive = 25` in `[Peer]` ergänzen |
| Endpoint nicht auflösbar | CT-DNS kaputt (Hostnamen müssen *vor* dem Tunnelstart via Router-DNS auflösen) | DHCP/DNS des CT prüfen; kein separates `resolvconf`-Gefummel nötig |
| `wg-quick up` schlägt im Log fehl | Config ungültig oder Interface schon da | Log im Diagnose-Ergebnis lesen; sauber neu: „■ Trennen“ → Config erneut speichern |
| Config wird beim Einfügen abgelehnt | Windows-Zeilenenden (CRLF)/BOM, Text vor `[Interface]`, oder `wg-quick strip` stolpert | Behoben: Normalisierung + Block ab `[Interface]` + eigener Parser als Fallback (Keys als 32-Byte-Base64) – die Config wird dann gespeichert, der Tunnel-Start entscheidet |
| `wg-quick up` scheitert an Routen (`rtnetlink: Cannot add`) | Proton-`AllowedIPs` enthält `::/0`, CT hat aber keine globale IPv6 | Behoben: Beim Speichern werden IPv6-Einträge (`::/0`, `Address`, `DNS`) auf IPv4-only-CTs automatisch entfernt (Hinweis im Toast) |
| `resolvconf not found` im wg-quick-Log | Paket fehlt (Proton-Config setzt `DNS = …`) | Behoben: `resolvconf` ist in den apt-Listen von Install + Update |
| Tunnel startet nicht neu, obwohl Watchdog aktiv sein sollte | Watchdog in den UI-Einstellungen deaktiviert (`watchdog: false`) | In der UI „Firewall & Einstellungen“ → Tunnel-Watchdog einschalten (oder `WATCHDOG=1 UPDATE=1`) |
| LAN-Client pingt Gateway, kommt aber nicht ins Internet (Forward-Counter bleiben 0) | IPv6-Tabelle war fälschlich `table inet proxvpn6` mit leerer `forward`-Chain `policy drop` und hat damit auch IPv4-Verkehr verworfen | Behoben: IPv6-Kill-Switch ist jetzt `table ip6 proxvpn6`; `UPDATE=1` + Einstellungen speichern/Regen lädt die Tabellen neu |
| Kachel „Tunnel“ grün / frischer Handshake, aber Test & Browser scheitern mit `Resolving timed out` | Proxmox-Start-Hook hat `/etc/resolv.conf` mit nicht erreichbarem Host-DNS überschrieben; `DNS = 10.2.0.1` wird ignoriert | Behoben: `proxvpn-resolvfix.service` (per `UPDATE=1` nachrüsten) — `/etc/resolv.conf` muss Symlink auf `../run/resolvconf/resolv.conf` sein |
| Handshake & DNS ok, aber HTTPS-Test läuft in Timeout (kleine Pakete gehen, große TLS-Antworten nicht) | wg-quick-Default-MTU 1420 ist auf Strecken mit kleinerem Path-MTU (PPPoE/VPN/NAT) zu groß | Behoben: Backend ergänzt bei Proton-Configs ohne MTU automatisch `MTU = 1280` (eine explizite `MTU = ...` bleibt erhalten) |

Von Hand auf dem Host debuggen:

```bash
pct exec <CT-ID> -- ls -l /dev/net/tun
pct exec <CT-ID> -- wg show proton
pct exec <CT-ID> -- journalctl -b -u wg-quick@proton -n 50 --no-pager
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
table ip6 proxvpn6 { forward: policy drop; postrouting: masquerade oifname "proton" }
```

⚠️ Ohne `ALLOW_CIDR` darf **jedes** Gerät im LAN das Gateway als Default-Gateway
setzen. Wenn das nicht gewünscht ist, `ALLOW_CIDR` beim Installieren angeben.
Der Kill Switch schützt **weitergeleiteten** Traffic der LAN-Clients; der
Container selbst (z. B. der Public-IP-Test) ist nicht blockiert.

### Variante A vs. Variante B (eigenes VPN-LAN)

**Variante A – One-Armed-Gateway (Default, `VPN_LAN=0`)**

- Ein einziges Interface `eth0` an `vmbr0` trägt sowohl LAN-Traffic als auch den
  WireGuard-Uplink zu Proton.
- Clients im **gleichen L2-Segment** wie `vmbr0` bekommen die LXC-IP als
  Default-Gateway (per Router-DHCP/statisch) oder der Router bekommt eine
  statische Route für weitere Subnetze.
- Kein zweiter Port, kein Switch-VLAN nötig; ideal, wenn nur einzelne Geräte
  oder das bestehende LAN über das Gateway gehen sollen.

**Variante B – eigenes VPN-LAN (`VPN_LAN=1`, empfohlen für ein getrenntes
VPN-Netz)**

- Der CT bekommt ein zweites Interface `eth1` an einer **separaten Bridge**
  (`LAN2_BRIDGE`, Default `vmbr1`). Diese Bridge nutzt einen zweiten
  physischen Port oder ein 802.1Q-VLAN am Host; sie darf **nicht** dieselbe
  Bridge wie `vmbr0` sein.
- Am zweiten Port hängt ein eigener Switch bzw. ein VLAN-Access-Port. Geräte
  dort bekommen per DHCP automatisch IP, Gateway (`LAN2_IP`, Default
  `10.20.0.1`) und DNS (`LAN2_DNS`) vom CT.
- Der CT forwardet **nur** `eth1` (VPN-Subnetz) ↔ `proton` und masqueradet auf
  `proton`. LAN1/Proxmox und das VPN-LAN sind gegenseitig isoliert
  (`lan2_isolation`-Drops), auch wenn der Kill Switch in der UI kurz
  ausgeschaltet wird; die Web-UI auf Port 8090 ist von `eth1` nicht erreichbar.
- Bei getrenntem Tunnel blockt der Kill Switch DHCP-Clients des VPN-LANs
  komplett – kein Leak ins LAN oder direkt ins Internet.
- Voraussetzung: zweiter freier Netzwerkport (oder VLAN-tauglicher Switch und
  Trunk am Host). Der Installer kann die Bridge mit `LAN2_PORT=<port>`
  anlegen; alternativ legst du sie vorher in der Proxmox-UI an. Bei einem
  einzigen Host-Port mit VLAN-Trunk im Switch beispielsweise eine Linux-VLAN-
  Schnittstelle `enp1s0.20` in Proxmox anlegen und
  `LAN2_PORT=enp1s0.20` übergeben.
- `LAN2_DNS` sollte ein öffentlicher Resolver (Standard `1.1.1.1,9.9.9.9`) oder
  ein durch den Tunnel erreichbarer DNS sein. Ein AdGuard/Pi-hole im LAN1 ist
  vom VPN-LAN absichtlich nicht erreichbar (Isolation); LAN1-Clients können
  AdGuard/Pi-hole dagegen weiter über den DNS-Bypass nutzen.
- Bestehende Installation nachrüsten (einmaliger CT-Neustart):
  `VPN_LAN=1 LAN2_BRIDGE=vmbr1 UPDATE=1 bash -c "$(wget -qLO - ...)"`.
  Bei späteren Updates bleiben `lan2.json`, `net1` und der DHCP-Dienst
  erhalten; `VPN_LAN=1` (mit denselben `LAN2_*`-Werten) schreibt sie neu.

**Anonymität:** Beide Varianten nutzen denselben Proton-Tunnel und denselben
Kill Switch. Variante B macht das Surfen nicht „automatisch anonym“, sondern
sorgt für saubere **Netztrennung**: dediziertes VPN-LAN, vom Hersteller
mitgeliefertes DHCP/DNS, kein Zugriff auf LAN1/Proxmox und keine Chance, dass
ein Gerät versehentlich am Tunnel vorbei ins Heimnetz routet. Für anonymes
Surfen zählt zusätzlich, dass du im Browser nicht in persönliche Konten
eingeloggt bist, keine identifizierenden Geräte-/Browser-Merkmale preisgibst
und den Proton-Zugang nicht mit Klarnamen verknüpfst.

## Was der „Test“ wirklich prüft

`POST /api/test` fragt mehrere IP-Dienste (ipify, ifconfig.me, icanhazip)
**gebunden an das WireGuard-Interface** ab (`curl --interface proton`).
Eine Antwort kann also nur durch den Tunnel kommen – anders als vorher, wo
`api.ipify.org` einfach per Default-Route abgefragt wurde. Die **direkte** IP
wird zusätzlich **an `eth0` gebunden** ermittelt (`curl --interface eth0`),
damit bei aktivem Tunnel nicht versehentlich die Tunnel-IP als „direkt“ gilt.
Bei getrenntem Tunnel zeigt der Test die Situation ehrlich an.

## Update

```bash
UPDATE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ProxVPN/main/install/proxvpn.sh)"
```

Das aktualisiert App + Backend + Frontend im bestehenden Container. Dabei werden
auch **Kill Switch, systemd-Unit und Watchdog** neu geschrieben, damit ältere
Installationen auf denselben Stand wie eine Neuinstallation kommen. Die
WireGuard-Config bleibt unberührt. `wget` wird beim Update mitinstalliert
(nötig für den Quell-Download) und `apt` wiederholt fehlgeschlagene Läufe
automatisch.

- **Passwort** bleibt erhalten. Wurde der Container noch **vor** der
  Auth-Einführung installiert (keine `auth.json`), erzeugt das Update ein
  Passwort und gibt es aus. Mit `WEB_PASSWORD=...` setzt du es beim Update
  explizit neu.
- **UI-Einstellungen** (`killswitch`, `dns_servers`, `allow_cidr`, `watchdog`)
  bleiben erhalten. Explizit übergebene Env-Variablen (`KILL_SWITCH=0/1`,
  `WATCHDOG=0/1`, `DNS_SERVERS=...`, `ALLOW_CIDR=...`) überschreiben sie.
- **Watchdog** wird nur aktiviert, wenn `watchdog` in den Einstellungen `true`
  ist (bzw. `WATCHDOG=1` gesetzt wurde); bei `false` wird der Timer deaktiviert.
- **TUN-Passthrough** wird nachgerüstet, falls `/dev/net/tun` fehlt (ein
  CT-Neustart); scheitert der Start, werden die Zeilen automatisch zurückgerollt.
- Die UI wird am Ende vom Host aus auf Erreichbarkeit geprüft.

Alternativ nur die App von Hand aktualisieren (Config, Unit und Firewall bleiben
dann unangetastet):

```bash
pct exec <CT-ID> -- bash -ec '
  set -e
  rm -rf /tmp/proxvpn-stage && mkdir -p /tmp/proxvpn-stage
  wget -q -t 2 -T 60 -O /tmp/proxvpn.tar.gz https://github.com/HatchetMan111/ProxVPN/archive/refs/heads/main.tar.gz
  gzip -t /tmp/proxvpn.tar.gz
  tar -xzf /tmp/proxvpn.tar.gz -C /tmp/proxvpn-stage --strip-components=1
  cp -a /tmp/proxvpn-stage/. /opt/proxvpn/
  rm -rf /tmp/proxvpn-stage /tmp/proxvpn.tar.gz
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
    ├── backend/                  # FastAPI (main.py, watchdog.py, requirements.txt)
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
| `/api/test` | POST | Public-IP-Test **durch** das Tunnel-Interface (+ direkte IP via `eth0`) |
| `/api/config` | POST | WireGuard-Config speichern (validiert, Auto-Start, Auto-Reconnect); Config bleibt gespeichert, ein fehlgeschlagener Tunnelstart kommt als `tunnel_error` in der 200-Antwort |
| `/api/diagnose` | POST | Tunnel-Kette prüfen (Config, TUN, Handshake, Endpoint, Log des aktuellen Boots) mit konkretem Hinweis |
| `/api/settings` | GET/POST | Kill Switch, DNS-Server, CIDR, Watchdog (baut Firewall neu, rollt bei Fehler zurück) |
| `/api/dnstest` | POST | Erreichbarkeitstest der DNS-Server (Port 53), optional für ungespeicherte Draft-Liste |
| `/api/stats` | GET | Traffic-Zähler aus der Forward-Chain |
| `/api/logs` | GET | letzte Service-Logzeilen (aktueller Boot) |

Fehler werden immer als **komplette Meldungskette** zurückgegeben
(Command, Exit-Code, stdout, stderr) und im Installer auch im `bash -x`-Trace.

## Tests

```bash
bash test/harness.sh     # offline, kein Proxmox, kein Root (61 Checks)
```

Die CI (GitHub Actions) prüft zusätzlich `bash -n`, ShellCheck (`-S warning`)
und die Python-Syntax.

## Getesteter Ablauf (Referenz)

1. Einzeiler auf dem PVE-Host → CT mit nächster freier ID wird erstellt
   (TUN-Passthrough vor dem ersten Start, Netzwerk-/DNS-Wait, apt-Retries)
2. Installer verifiziert selbst: `systemctl is-active proxvpn` + HTTP-Check auf
   `/api/health` im CT **und** Erreichbarkeit vom Host (`http://<CT-IP>:8090/api/health`)
3. Web UI öffnen, mit dem Summary-Passwort anmelden, Proton-Config speichern →
   Tunnel startet automatisch; „Test“ beweist die öffentliche IP durch den Tunnel
4. `pct reboot <CT-ID>` → `onboot: 1` startet den CT, systemd startet die App nach
   `network-online.target`, `wg-quick@proton` bringt den Tunnel automatisch wieder hoch
5. Web UI wieder erreichbar unter `http://<LXC-IP>:8090`, Login mit dem Passwort
6. `UPDATE=1` aktualisiert App, Unit, Firewall und Watchdog und behält Config,
   Passwort und UI-Einstellungen

## License

MIT – siehe [LICENSE](LICENSE).
