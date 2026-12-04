# Gardener – Proxmox LXC Installer

Einzeiler-Installer im Stil der **Proxmox VE Community Scripts** für
[**Gardener**](https://github.com/mniedermaier/gardener) – den Open-Source-Planer
für Selbstversorgung: Beete, Tiere, Ernte, Vorratshaltung und der Rechner
„Kann mein Garten meine Familie ernähren?“.

```
┌──────────────────────────────────────────────────────────────┐
│  Browser  ──►  nginx :8080  ──►  React-PWA (statischer Build)│
│                     │                                        │
│                     └──►  /api/  ──►  Express :3001 (Loopback)│
│                                            └── SQLite        │
└──────────────────────────────────────────────────────────────┘
```

## Installation (Einzeiler)

Auf dem **Proxmox-Host** als root (`sudo -i`):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Gardener-Proxmox/main/install/gardener.sh)"
```

Das Script legt selbstständig einen **unprivilegierten Debian-LXC** an
(nächste freie CT-ID, 2 vCPU, 2 GB RAM, 8 GB Disk), installiert alle
Abhängigkeiten, baut die App im Container und richtet systemd + nginx ein.

Am Ende steht die fertige URL:

```
  Gardener – Self-Sufficiency-Planer
  ────────────────────────────────────────────────────────────
  Web-UI        : http://10.0.0.42:8080
  Sync-API      : http://10.0.0.42:8080/api/health
  Container     : CT 301 (gardener) · 2 vCPU · 2048 MB RAM · 8 GB
  Storage       : local-lvm
  Autostart     : onboot=1, gardener.service enabled
```

**Ohne Rückfrage** (Automatisierung): `... | bash -s -- --yes`
bzw. `bash -c "$(wget -qLO - <URL>)" -- --yes`.

## Optionen

| Option | Bedeutung |
|---|---|
| `--id <N>` | CT-ID erzwingen (Standard: nächste freie) |
| `--hostname <name>` | CT-Name (Standard: `gardener`) |
| `--ram <MB>` / `--disk <GB>` / `--cores <N>` | Ressourcen (2048 / 8 / 2) |
| `--port <N>` | Web-Port im Container (Standard: 8080) |
| `--bridge <name>` | Linux-Bridge (Standard: `vmbr0`) |
| `--storage <name>` | Rootfs-Storage (Standard: **automatisch, Thin-Pool bevorzugt**) |
| `--template <name>` | Debian-Template (Standard: automatisch, arch-korrekt) |
| `--auth` | **Basic-Auth** vor Web-UI und API (Benutzer `gardener`, Passwort generiert) |
| `--auth-user <name>` / `--auth-pass <pw>` | Zugangsdaten explizit setzen |
| `--yes` / `-y` | keine Rückfrage |

### Storage-Auswahl

Ohne `--storage` wählt der Installer automatisch und in dieser Reihenfolge:

1. **`lvmthin` (Thin-Pool)** – z. B. `local-lvm`
2. `zfspool` / `zfs`
3. `lvm`
4. `dir`

Vor der Wahl wird der freie Platz geprüft; reicht er nicht für `--disk`, bricht
das Script mit einer klaren Meldung ab, statt einen halbfertigen Container zu
hinterlassen. So landen neue Container auf dem großen Pool und nie auf der
Host-Root-Platte.

## Verwaltung

```bash
# Status (Service, HTTP-Codes, IP)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Gardener-Proxmox/main/install/gardener.sh)" -- --status

# Update (neuer Build des gepinnten Upstream-Commits, Daten bleiben erhalten)
bash -c "$(wget -qLO - ...gardener.sh)" -- --update

# Zugriffsschutz nachträglich aktivieren
bash -c "$(wget -qLO - ...gardener.sh)" -- --update --auth

# Entfernen
bash -c "$(wget -qLO - ...gardener.sh)" -- --uninstall
```

`--update` und `--status` starten einen gestoppten Container selbst und finden
ihn über den Hostnamen; alternativ `--id <N>`.

## Sync zwischen Geräten

Die App speichert standardmäßig **im Browser** (localStorage, offline-fähig).
Für mehrere Geräte läuft im Container eine kleine Sync-API (Express + SQLite,
ein Snapshot, Last-Write-Wins):

1. `http://<CT-IP>:8080` öffnen
2. **Einstellungen → Backend** → `/api` eintragen
   (die App erkennt die API automatisch über `/api/health` auf derselben Origin)
3. Fertig – Änderungen werden automatisch gepusht und gepullt.

Die API lauscht ausschließlich auf `127.0.0.1:3001`; der Browser erreicht sie
nur über den nginx-Proxy auf `:8080`. Mit `--auth` schützt Basic-Auth die
gesamte Seite inklusive `/api/`.

## Reboot-Sicherheit

* `onboot: 1` in der CT-Config → Container startet mit dem Host
* `gardener.service`: `systemctl enable`, `Restart=always`,
  `After=network-online.target`, läuft als eigener Benutzer `gardener`
  (gehärtet: `NoNewPrivileges`, `ProtectSystem=full`, `ProtectHome`)
* `nginx.service` ist enabled und liefert die gebaute PWA
* SQLite-Datenbank liegt unter `/opt/gardener/data/gardener.db` (bleibt bei
  `--update` erhalten)

## Architektur-Entscheidungen

**LXC, keine VM.** Die App ist eine React-PWA (statischer Build, ~2,6 MB) plus
eine kleine Express-API mit SQLite. Kein Compiler, kein Docker, kein
GPU-Zugriff – 2 GB RAM genügen.

**Debian-Node-first, kein nodejs.org-Tarball.** Das offizielle x64-Binary von
nodejs.org setzt `x86-64-v2` voraus und stirbt auf älteren PVE-CPUs stumm.
Debian-13 liefert Node **20.19.2**, das Vite 8 (`^20.19.0 || >=22.12.0`)
erfüllt. Erst wenn die Version nicht reicht, richtet der Installer NodeSource
ein – ebenfalls als Debian-Paket.

**`better-sqlite3` wird gepatcht.** Upstream pinnt `^13.0.3` (engines `>=22`),
was unter Node 20 mit **Exit 139 (Segfault)** stirbt. Der Installer setzt im
Container `^12.11.1` (identische API, unterstützt 20.x/22.x/24.x) und prüft
danach hart, dass das native Modul lädt – vor dem Service-Start, nicht danach.

**Upstream ist auf einen Commit gepinnt** (`01341fb`, main @ 2026-10-10), damit
der Build reproduzierbar bleibt. `--update` baut genau diesen Commit neu.

## Voraussetzungen

* Proxmox VE 8.x/9.x
* Internetzugang des Hosts (Template, apt, npm)
* Root-Shell auf dem Host

## Fehlersuche

Das Script bricht bei Fehlern mit vollständiger Kette ab: Exit-Code, Zeile,
Modus, CT-ID sowie Setup-Log, `journalctl -u gardener`, `nginx error.log` und
dem In-Container-Log. Für ein vollständiges Trace:

```bash
bash -x -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Gardener-Proxmox/main/install/gardener.sh)" 2>&1 | tee /tmp/gardener-debug.log
```

Häufige Ursachen:

| Symptom | Ursache / Lösung |
|---|---|
| CT startet nicht (`Failed to spawn`) | Template-Arch ≠ Host-Arch – das Script prüft das und nennt das gewählte Template |
| `DNS im CT bleibt defekt` | Resolver des Hosts liefert nicht durch; Script schreibt Fallback-Nameserver |
| `better-sqlite3 lädt nicht` | Node-Version zu alt/zu neu – `node -v` im CT prüfen (20.19+, 22.12+) |
| Web-UI 502 auf `/api/` | `systemctl status gardener` im CT; API bindet nur Loopback |

## Tests

```bash
./test/run-harness.sh     # 52 Cases, Mock-pct in User-Namespace, ohne Proxmox
./test/e2e-build.sh       # echter Build mit Node 20.19.2 + API-Roundtrip
```

Der Harness prüft u. a.: Storage-/Template-Wahl, Arch-Filter, gescheiterten
Spawn, DNS-Ausfall, nginx-Fehler, SQLite-Fehler, Build-Fehler, Basic-Auth,
`--update`/`--status`/`--uninstall`, den `--`-Trenner der Einzeiler-Form und
das Selbststarten eines gestoppten Containers.

`e2e-build.sh` klont den gepinnten Upstream-Commit, wendet die echten Patches
an, baut Frontend und Backend, startet die API und prüft `/api/health`,
`POST`/`GET /api/sync`, Loopback-Bindung und Persistenz über einen Neustart.
`test/ui-check.mjs` prüft die ausgelieferte UI in Chromium (Rendering,
Konsolenfehler, CSP, Service Worker, Reload).

## Dateien

```
install/gardener.sh                     Host-Installer (Einzeiler)
deploy/inner.sh                         In-Container-Setup (Build + Services)
deploy/gardener.service                 systemd-Unit der Sync-API
deploy/nginx-gardener.conf              nginx-Server-Block (:8080 + /api/-Proxy)
deploy/nginx-security-headers.conf      CSP & Security-Header
test/run-harness.sh                     Mock-Harness
test/e2e-build.sh                       echter Build-/API-Test
test/ui-check.mjs                       Browser-UI-Test (Playwright)
```

## Lizenz / Danksagung

Installer: MIT. Die App **Gardener** stammt von
[mniedermaier](https://github.com/mniedermaier/gardener) (MIT) und wird hier
unverändert (bis auf die zwei dokumentierten Kompatibilitäts-Patches) aus dem
Upstream-Repo gebaut.
