#!/bin/bash
# =============================================================================
# Gardener – Self-Sufficiency-Planer · Proxmox LXC Installer
# (Community-Scripts-Stil, Einzeiler-Installation)
#
# Repo:    https://github.com/HatchetMan111/Gardener-Proxmox
# Upstream: https://github.com/mniedermaier/gardener (MIT)
# App:     Garten-/Selbstversorgungs-Planer (Beete, Tiere, Ernte, Vorratshaltung,
#          Selbstversorgungs-Rechner) als React-19-PWA mit lokaler Sync-API
#          (Express + SQLite) für mehrere Geräte im Heimnetz.
# Stack:   nginx (statischer PWA-Build) + Node.js (Express) + systemd
# Web-UI:  http://<CT-IP>:8080
#
# Einzeiler:
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Gardener-Proxmox/main/install/gardener.sh)"
#
# Modi:
#   (keine)        Neu-Installation (nächste freie CT-ID)
#   --update       App auf den gepinnten Upstream-Commit aktualisieren
#   --uninstall    Container entfernen (--purge für Reste)
#   --status       Service-/HTTP-Status des bestehenden Containers
#   --id <N>       Explizite CT-ID (für --update/--uninstall/--status)
#   --ram <MB>     RAM in MB (Standard 2048)
#   --disk <GB>    Disk in GB (Standard 8)
#   --cores <N>    vCPU (Standard 2)
#   --hostname X   CT-Hostname (Standard: gardener)
#   --port <N>     Web-Port im CT (Standard 8080)
#   --bridge X     Linux-Bridge (Standard: vmbr0)
#   --storage X    Rootfs-Storage (Standard: automatisch, Thin-Pool bevorzugt)
#   --template X   Debian-Template (Standard: automatisch amd64/arm64)
#   --auth         Basic-Auth vor Web-UI + API (Benutzer/Passwort, Standard: aus)
#   --auth-user X  Basic-Auth-Benutzer (Standard: gardener)
#   --auth-pass X  Basic-Auth-Passwort (Standard: generiert, wird angezeigt)
#   --yes          Keine Rückfrage (für Automatisierung)
#
# Fehlerkette: set -Eeuo pipefail + ERR-Trap gibt Exit-Code, Zeile, Modus,
# CT-ID, Setup-Log, journalctl- und nginx-Auszüge aus und bietet ein bash -x-Log.
# =============================================================================

set -Eeuo pipefail

# ---------- Variablen (oben, Community-Scripts-Konform) ----------------------
APP_NAME="gardener"
APP_TITLE="Gardener – Self-Sufficiency-Planer"
APP_DIR="/opt/gardener"
APP_REPO="https://github.com/mniedermaier/gardener.git"
# Gepinnter Upstream-Commit (main @ 2026-10-10, v1.0.0). Upstream-Neuerungen
# erst nach Prüfung übernehmen – der Build hängt an Node/Vite-Versionen.
APP_REF="01341fb2badc3b85c383d57b291e67bb3cbb7fed"
APP_PORT="${GARDENER_PORT:-8080}"
API_PORT=3001

CTID=""
CT_HOSTNAME="gardener"
CT_RAM=2048
CT_DISK=8
CT_CORES=2
CT_BRIDGE="vmbr0"
CT_STORAGE=""          # leer ⇒ automatische Wahl (Thin-Pool bevorzugt)
CT_TEMPLATE=""         # leer ⇒ automatische Wahl
CT_OS="debian"
CT_UNPRIVILEGED=1
CT_ONBOOT=1
ASSUME_YES=0
MODE="install"
AUTH_ENABLE=0
AUTH_USER="gardener"
AUTH_PASS=""

ONE_LINER="bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Gardener-Proxmox/main/install/gardener.sh)\""
RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/Gardener-Proxmox/main"
TEMPLATE_STORAGE="local"

# ---------- Farben / Helper -------------------------------------------------
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
info()  { echo -e "${BLUE}ℹ${NC} $*"; }
ok()    { echo -e "${GREEN}✔${NC} $*"; }
warn()  { echo -e "${YELLOW}⚠${NC} $*"; }
err()   { echo -e "${RED}✗${NC} $*" >&2; }
header(){ echo -e "\n${BOLD}=== $* ===${NC}"; }
die()   { err "$*"; exit 1; }

SETUP_LOG="/tmp/${APP_NAME}-setup.log"
: > "$SETUP_LOG" 2>/dev/null || true

# ---------- Fehlerkette ----------------------------------------------------
on_error() {
  local ec=$1 line=$2
  echo -e "\n${RED}${BOLD}████████  INSTALLATION FEHLGESCHLAGEN  ████████${NC}" >&2
  err "Exit-Code    : $ec"
  err "Zeile        : $line"
  err "Modus        : $MODE"
  err "CT-ID        : ${CTID:-<noch nicht vergeben>}"
  err "Hostname     : $CT_HOSTNAME"
  err "Web-Port     : $APP_PORT"
  echo -e "\n${YELLOW}--- Letzte 40 Zeilen Setup-Log (Host) ---${NC}" >&2
  if [ -s "${SETUP_LOG}" ]; then tail -n 40 "${SETUP_LOG}" >&2 || true; else echo "(leer)" >&2; fi
  if [ -n "${CTID:-}" ] && command -v pct >/dev/null 2>&1; then
    echo -e "\n${YELLOW}--- CT-Status ---${NC}" >&2
    pct status "$CTID" >&2 2>/dev/null || echo "(CT nicht abfragbar)" >&2
    echo -e "\n${YELLOW}--- gardener.service (letzte 30) ---${NC}" >&2
    pct exec "$CTID" -- journalctl -u gardener.service -n 30 --no-pager >&2 2>/dev/null || true
    echo -e "\n${YELLOW}--- nginx error.log (letzte 15) ---${NC}" >&2
    pct exec "$CTID" -- tail -n 15 /var/log/nginx/error.log >&2 2>/dev/null || true
    echo -e "\n${YELLOW}--- In-Container-Setup-Log (letzte 40) ---${NC}" >&2
    pct exec "$CTID" -- tail -n 40 /var/log/gardener-inner.log >&2 2>/dev/null || true
  fi
  echo -e "\n${YELLOW}--- Nächste Schritte ---${NC}" >&2
  echo "• Vollständiges Trace-Log erzeugen:" >&2
  echo "    ${ONE_LINER} -x 2>&1 | tee /tmp/gardener-debug.log" >&2
  echo "  (alternativ: bash -x ./gardener.sh)" >&2
  echo "• Im Container nachsehen:" >&2
  echo "    pct exec ${CTID:-<id>} -- journalctl -u gardener.service -n 80 --no-pager" >&2
  echo "    pct exec ${CTID:-<id>} -- systemctl status nginx --no-pager" >&2
  echo "    pct exec ${CTID:-<id>} -- cat /var/log/gardener-inner.log" >&2
  echo "• Sauber neu installieren:" >&2
  echo "    pct destroy ${CTID:-<id>} --purge && ${ONE_LINER}" >&2
  echo "${RED}████████████████████████████████████████████${NC}" >&2
}
trap 'on_error $? $LINENO' ERR

# ---------- Argumente ------------------------------------------------------
# Grube 8: bash -c "$(wget -qLO - URL)" belegt $0 mit dem ersten Argument.
if [[ "${0}" == -* ]]; then set -- "${0}" "$@"; fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update)      MODE="update"; shift ;;
    --uninstall)   MODE="uninstall"; shift ;;
    --status)      MODE="status"; shift ;;
    --id)          CTID="${2:?--id braucht eine Zahl}"; shift 2 ;;
    --ram)         CT_RAM="${2:?--ram braucht MB}"; shift 2 ;;
    --disk)        CT_DISK="${2:?--disk braucht GB}"; shift 2 ;;
    --cores)       CT_CORES="${2:?--cores braucht eine Zahl}"; shift 2 ;;
    --hostname)    CT_HOSTNAME="${2:?--hostname braucht einen Namen}"; shift 2 ;;
    --port)        APP_PORT="${2:?--port braucht eine Zahl}"; shift 2 ;;
    --bridge)      CT_BRIDGE="${2:?--bridge braucht einen Namen}"; shift 2 ;;
    --storage)     CT_STORAGE="${2:?--storage braucht einen Namen}"; shift 2 ;;
    --template)    CT_TEMPLATE="${2:?--template braucht einen Namen}"; shift 2 ;;
    --auth)        AUTH_ENABLE=1; shift ;;
    --auth-user)   AUTH_USER="${2:?--auth-user braucht einen Namen}"; AUTH_ENABLE=1; shift 2 ;;
    --auth-pass)   AUTH_PASS="${2:?--auth-pass braucht einen Wert}"; AUTH_ENABLE=1; shift 2 ;;
    --purge)       PURGE=1; shift ;;
    --yes|-y)      ASSUME_YES=1; shift ;;
    --)            shift ;;   # Grube 41: "bash -c ... -- --update" belegt $0 mit "--"
    -h|--help)     sed -n '2,45p' "$0"; exit 0 ;;
    *)             die "Unbekannte Option: $1 (siehe --help)" ;;
  esac
done
PURGE="${PURGE:-0}"

# ---------- Root-/Umgebungsprüfung ----------------------------------------
if [[ $EUID -ne 0 ]]; then
  die "Dieses Script muss als root auf dem Proxmox-Host laufen (sudo -i)."
fi
command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das hier auf einem Proxmox-Host?"
command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden – kein Proxmox-Host?"
if ! command -v wget >/dev/null 2>&1; then
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq wget ca-certificates >/dev/null 2>&1 || die "wget fehlt und konnte nicht installiert werden."
fi

# Basic-Auth-Passwort: bei --auth ohne --auth-pass generieren (wird angezeigt).
if [ "$AUTH_ENABLE" -eq 1 ] && [ -z "$AUTH_PASS" ]; then
  AUTH_PASS="$(openssl rand -base64 24 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 16)"
  [ -n "$AUTH_PASS" ] || AUTH_PASS="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' | head -c 16)"
fi

# ---------- Host-Architektur / Template -----------------------------------
# Reiner bash-Vergleich gegen eine Liste. WICHTIG: kein `grep -q` in einer
# Pipeline – unter `set -o pipefail` beendet grep -q die Pipeline vorzeitig,
# der Upstream (awk) stirbt an SIGPIPE (Exit 141) und die Pipeline gilt als
# fehlgeschlagen, obwohl das Muster gefunden wurde.
line_in_list() {
  local needle="$1" list="$2"
  [[ $'\n'"$list"$'\n' == *$'\n'"$needle"$'\n'* ]]
}

# Storage-Zeile aus `pvesm status` auswerten → "type avail_gb".
# Format ist NICHT spaltenstabil: Größen erscheinen je nach pvesm-Version als
# nackte KB-Zahl ("48412872") oder human-readable ("156.00 GiB"), also zwei
# Felder. Deshalb von hinten parsen: letztes Feld ist "NN.NN%", davor
# optional eine Einheit, davor der Wert.
storage_info() {
  local name="$1" st="$2"
  printf '%s\n' "$st" | awk -v n="$name" '
    NR>1 && $1==n {
      type=$2
      i=NF; unit=""
      pct=$i
      i--
      if ($i ~ /^(KiB|MiB|GiB|TiB|KB|MB|GB|TB|K|M|G|T)$/) { unit=$i; i-- }
      val=$i + 0
      if (unit ~ /^(TiB|TB|T)$/)       gb = val * 1024
      else if (unit ~ /^(GiB|GB|G)$/)  gb = val
      else if (unit ~ /^(MiB|MB|M)$/)  gb = val / 1024
      else if (unit ~ /^(KiB|KB|K)$/)  gb = val / 1024 / 1024
      else                              gb = val / 1024 / 1024   # KB-Spalte
      printf "%s %.0f\n", type, gb
      exit
    }'
}

host_arch() {
  local a; a="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  case "$a" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *)             echo "$a" ;;
  esac
}

# Grube 5: pct create akzeptiert ein fehlendes Template, scheitert erst beim Start.
template_exists() {
  local t="$1" list
  list="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' || true)"
  line_in_list "$t" "$list"
}

prepare_template() {
  local arch; arch="$(host_arch)"
  info "Host-Architektur: $arch"

  if [ -n "$CT_TEMPLATE" ]; then
    template_exists "$CT_TEMPLATE" || die "Template $CT_TEMPLATE nicht im Storage $TEMPLATE_STORAGE (pveam list)."
    ok "Template (explizit): $CT_TEMPLATE"
    return 0
  fi

  local avail
  avail="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' || true)"
  # Grube 31a: Arch-Filter ist Pflicht – im Cache können arm64- und amd64-
  # Templates liegen, sort -rV würde arm64 bevorzugen (unbootbar auf amd64).
  CT_TEMPLATE="$(echo "$avail" | grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar\.(zst|gz)" | sort -rV | head -1 || true)"

  if [ -z "$CT_TEMPLATE" ]; then
    info "Kein passendes Debian-Template lokal – aktualisiere pveam ..."
    pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen (weiter mit lokalem Index)."
    avail="$(pveam available --section system 2>/dev/null | awk '{print $2}' | sed 's|.*/||' || true)"
    [ -n "$avail" ] || avail="$(pveam available 2>/dev/null | awk '{print $2}' | sed 's|.*/||' || true)"
    CT_TEMPLATE="$(echo "$avail" | grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar\.(zst|gz)" | sort -rV | head -1 || true)"
    [ -n "$CT_TEMPLATE" ] || die "Kein Debian-12/13-Template für ${arch} in pveam available gefunden."
    info "Lade Template $CT_TEMPLATE ..."
    pveam download "$TEMPLATE_STORAGE" "$CT_TEMPLATE" >/dev/null 2>&1 \
      || die "pveam download $CT_TEMPLATE fehlgeschlagen (Storage $TEMPLATE_STORAGE: Platz/Content vztmpl?)."
  fi

  template_exists "$CT_TEMPLATE" || {
    err "Template $CT_TEMPLATE nach dem Download nicht in $TEMPLATE_STORAGE sichtbar."
    err "Verfügbar: $(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' | tr '\n' ' ')"
    err "Prüfen: pveam list $TEMPLATE_STORAGE · Storage-Content 'vztmpl' aktiv?"
    exit 1
  }
  ok "Template: $CT_TEMPLATE"
}

# ---------- Storage-Wahl (Thin-Pool bevorzugt) ----------------------------
# Der Host hat eine kleine Root-Platte und einen großen LVM-Thin-Pool
# (~157 GB). Neue Container sollen automatisch auf dem Thin-Pool landen.
# pvesm status: Name Type Status Total Used Available
select_storage() {
  if [ -n "$CT_STORAGE" ]; then
    ok "Storage (explizit): $CT_STORAGE"
    return 0
  fi
  local st
  st="$(pvesm status 2>/dev/null || true)"
  if [ -z "$st" ]; then
    CT_STORAGE="local-lvm"
    warn "Kein aktiver Container-Storage erkannt (pvesm status leer) – verwende $CT_STORAGE (bitte prüfen)."
    return 0
  fi
  # 1. Thin-Pool (lvmthin), 2. zfs/zfspool, 3. lvm, 4. dir – nur aktive.
  CT_STORAGE="$(echo "$st" | awk 'NR>1 && $2=="lvmthin" && $3=="active" {print $1; exit}')"
  local kind="LVM-Thin-Pool"
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="$(echo "$st" | awk 'NR>1 && ($2=="zfspool" || $2=="zfs") && $3=="active" {print $1; exit}')"
    kind="ZFS-Pool"
  fi
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="$(echo "$st" | awk 'NR>1 && $2=="lvm" && $3=="active" {print $1; exit}')"
    kind="LVM"
  fi
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="$(echo "$st" | awk 'NR>1 && $2=="dir" && $3=="active" {print $1; exit}')"
    kind="Verzeichnis-Storage"
  fi
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="local-lvm"
    warn "Kein aktiver Container-Storage erkannt – verwende $CT_STORAGE."
    return 0
  fi
  # Platz prüfen: der Container braucht CT_DISK GB.
  local info avail_gb
  info="$(storage_info "$CT_STORAGE" "$st")"
  avail_gb="${info#* }"
  [ -n "$avail_gb" ] || avail_gb=0
  if [ "${avail_gb:-0}" -gt 0 ] && [ "$avail_gb" -lt "$CT_DISK" ]; then
    die "Storage $CT_STORAGE hat nur ${avail_gb} GB frei, benötigt ${CT_DISK} GB. Wähle mit --storage."
  fi
  ok "Storage: ${CT_STORAGE} (${kind}, ${avail_gb:-?} GB frei) – automatisch gewählt"
}

# ---------- CT-Helfer -----------------------------------------------------
find_free_id() {
  local id
  id="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "$id" =~ ^[0-9]+$ ]]; then echo "$id"; return 0; fi
  local max=100 v _
  while read -r v _; do
    [[ "$v" =~ ^[0-9]+$ ]] && (( v > max )) && max=$v
  done < <(pct list 2>/dev/null || true)
  echo $((max + 1))
}

# Grube 13/27: Name ist das letzte Feld von `pct list`; Fallback über pct config.
find_ct_id_by_hostname() {
  local name="$1" id _
  if [[ -n "${CTID:-}" ]]; then echo "$CTID"; return 0; fi
  while read -r id _; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    local cfg
    cfg="$(pct config "$id" 2>/dev/null || true)"
    if line_in_list "hostname: ${name}" "$cfg"; then echo "$id"; return 0; fi
  done < <(pct list 2>/dev/null || true)
  return 1
}

verify_ct_started() {
  local id="$1" i
  for i in $(seq 1 15); do
    [ "$(pct status "$id" 2>/dev/null | awk '{print $2}')" = "running" ] && return 0
    sleep 2
  done
  err "CT $id ist nach 30 s nicht 'running' (Status: $(pct status "$id" 2>/dev/null || echo unbekannt))."
  err "Häufige Ursache: Template-Architektur ≠ Host-Architektur."
  err "Neuversuch:  pct destroy $id --purge && ${ONE_LINER}"
  return 1
}

wait_ct_network() {
  local id="$1" ip i
  for ((i=1; i<=60; i++)); do
    # Grube 12: pct exec <id> -- <cmd>, sonst frisst pct das -I als eigene Option.
    ip="$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$ip" != 127.* ]]; then
      echo "$ip"; return 0
    fi
    sleep 2
  done
  return 1
}

# Grube 11/11a: DNS separat prüfen, 3 konsekutive Erfolge verlangen.
verify_ct_dns() {
  local id="$1" host="${2:-deb.debian.org}" ok_count=0 i
  for i in $(seq 1 8); do
    if pct exec "$id" -- getent hosts "$host" >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      [ "$ok_count" -ge 3 ] && return 0
    else
      ok_count=0
    fi
    sleep 2
  done
  warn "DNS im CT flaky – schreibe Fallback-Nameserver."
  local ns
  ns="$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  pct exec "$id" -- bash -c "printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\n' '${ns:-1.1.1.1}' > /etc/resolv.conf" >>"$SETUP_LOG" 2>&1 || true
  ok_count=0
  for i in $(seq 1 8); do
    if pct exec "$id" -- getent hosts "$host" >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      [ "$ok_count" -ge 3 ] && { ok "DNS-Fallback aktiv."; return 0; }
    else
      ok_count=0
    fi
    sleep 2
  done
  err "DNS im CT bleibt defekt."
  err "Diagnose: pct exec $id -- cat /etc/resolv.conf ; pct exec $id -- getent hosts $host"
  return 1
}

ensure_ct_running() {
  local id="$1"
  if [ "$(pct status "$id" 2>/dev/null | awk '{print $2}')" != "running" ]; then
    info "CT $id ist gestoppt – starte ihn."
    pct start "$id" || die "pct start $id fehlgeschlagen."
    verify_ct_started "$id" || die "CT $id startet nicht."
    wait_ct_network "$id" >/dev/null || die "CT $id bekam nach Start keine IP."
  fi
}

get_ct_ip() { wait_ct_network "$1"; }

# ---------- Assets pushen -------------------------------------------------
push_assets() {
  local id="$1" src
  pct exec "$id" -- mkdir -p /root/gardener-assets >/dev/null 2>&1 || true
  # Assets bevorzugt aus dem lokalen Repo (Entwicklung), sonst aus dem Raw-Repo.
  local here=""
  # Bei `bash -c "$(cat install.sh)"` ist BASH_SOURCE[0] leer – dann greift der
  # Raw-Download. Für lokale Läufe (./install/gardener.sh) und den Harness wird
  # ein vorhandenes Repo-Verzeichnis genutzt, damit nichts aus dem Netz muss.
  if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd 2>/dev/null || echo "")"
  fi
  if [ -z "$here" ] || [ ! -d "$here/deploy" ]; then
    for cand in "${GARDENER_REPO_DIR:-}" "$(pwd)" "$(pwd)/.." "/root/gardener-repo"; do
      if [ -n "$cand" ] && [ -f "$cand/deploy/inner.sh" ]; then here="$cand"; break; fi
    done
  fi
  for f in gardener.service nginx-gardener.conf nginx-security-headers.conf; do
    if [ -n "$here" ] && [ -f "$here/deploy/$f" ]; then
      src="$here/deploy/$f"
      pct push "$id" "$src" "/root/gardener-assets/$f" >/dev/null || die "pct push $f fehlgeschlagen."
    else
      src="$(mktemp)"
      wget -qO "$src" "${RAW_BASE}/deploy/$f" || die "Download von $f fehlgeschlagen (${RAW_BASE}/deploy/$f)."
      pct push "$id" "$src" "/root/gardener-assets/$f" >/dev/null || die "pct push $f fehlgeschlagen."
      rm -f "$src"
    fi
  done
  # In-Container-Script: lokal vorhanden ⇒ aus dem Repo, sonst aus dem Raw-Repo.
  if [ -n "$here" ] && [ -f "$here/deploy/inner.sh" ]; then
    pct push "$id" "$here/deploy/inner.sh" /root/gardener-inner.sh >/dev/null || die "pct push inner.sh fehlgeschlagen."
  else
    local tmp; tmp="$(mktemp)"
    wget -qO "$tmp" "${RAW_BASE}/deploy/inner.sh" || die "Download von deploy/inner.sh fehlgeschlagen."
    pct push "$id" "$tmp" /root/gardener-inner.sh >/dev/null || die "pct push inner.sh fehlgeschlagen."
    rm -f "$tmp"
  fi
  ok "Setup-Assets im CT abgelegt."
}

run_inner() {
  ensure_ct_running "$CTID"
  push_assets "$CTID"

  # Live-Ausgabe ist Pflicht: der Build dauert Minuten (apt, npm ci, Vite).
  # Früher ging die komplette Ausgabe in $SETUP_LOG – der Nutzer sah nach
  # "Setup-Assets im CT abgelegt" minutenlang NICHTS und hielt es für einen
  # Hänger (gemeldet aus CT 101). Jetzt: tee aufs Terminal UND ins Log.
  # Grube 14: pipefail im Inner, sonst maskiert tee einen Crash (Exit 0).
  info "Ausgabe des Container-Setups folgt live (apt → npm → Vite → nginx):"
  if ! pct exec "$CTID" -- env \
      PORT="$APP_PORT" API_PORT="$API_PORT" APP_DIR="$APP_DIR" \
      APP_REPO="$APP_REPO" APP_REF="$APP_REF" RUN_USER="gardener" \
      ASSET_DIR="/root/gardener-assets" \
      AUTH_ENABLE="$AUTH_ENABLE" AUTH_USER="$AUTH_USER" AUTH_PASS="$AUTH_PASS" \
      bash -c 'set -o pipefail; bash /root/gardener-inner.sh 2>&1 | tee /var/log/gardener-inner.log' \
      | tee "$SETUP_LOG"; then
    err "In-Container-Setup fehlgeschlagen. Letzte 40 Zeilen:"
    tail -n 40 "$SETUP_LOG" >&2 || true
    die "Setup im Container $CTID abgebrochen."
  fi
  pct exec "$CTID" -- rm -f /root/gardener-inner.sh >/dev/null 2>&1 || true
}

# ---------- Verifikation / Summary ---------------------------------------
# Übernimmt Benutzer/Passwort aus dem CT, damit --update und --status die
# tatsächlich gültigen Zugangsdaten anzeigen (Quelle der Wahrheit = CT-Datei).
read_back_auth() {
  local f
  f="$(pct exec "$CTID" -- cat /root/gardener-auth.txt 2>/dev/null || true)"
  [ -n "${f:-}" ] || return 0
  AUTH_ENABLE="$(echo "$f" | sed -n 's/^AUTH_ENABLE=//p' | head -1)"
  AUTH_USER="$(echo "$f" | sed -n 's/^AUTH_USER=//p' | head -1)"
  AUTH_PASS="$(echo "$f" | sed -n 's/^AUTH_PASS=//p' | head -1)"
  [ "${AUTH_ENABLE:-0}" = "1" ] || AUTH_ENABLE=0
  return 0
}

persist_auth() {
  # Inhalt per stdin pipen statt als verschachtelte Quotes im bash -c-String:
  # Passwörter mit Sonderzeichen ($, ', ") würden sonst zerlegt oder injizieren.
  printf 'AUTH_ENABLE=%s\nAUTH_USER=%s\nAUTH_PASS=%s\n' \
    "$AUTH_ENABLE" "$AUTH_USER" "$AUTH_PASS" \
    | pct exec "$CTID" -- bash -c 'umask 077; cat > /root/gardener-auth.txt; chmod 600 /root/gardener-auth.txt' \
      >/dev/null 2>&1 || true
}

verify_installation() {
  local ip="$1" svc http api_code
  header "Verifikation"
  svc="$(pct exec "$CTID" -- systemctl is-active gardener 2>/dev/null | head -1 || true)"
  [ "$svc" = "active" ] && ok "systemctl is-active gardener: active" \
    || { pct exec "$CTID" -- journalctl -u gardener -n 30 --no-pager >&2 2>/dev/null || true; die "gardener.service ist nicht active (Status: ${svc:-unbekannt})."; }

  # Grube 26: SPA antwortet evtl. mit Redirect → -L bei allen Health-Checks.
  http="$(pct exec "$CTID" -- curl -s -o /dev/null -w '%{http_code}' -L "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || true)"
  { [ "$http" = "200" ] || [ "$http" = "302" ]; } && ok "HTTP / = $http (Web-UI)" \
    || die "Web-UI antwortet nicht (HTTP ${http:-000}). pct exec $CTID -- tail -n 30 /var/log/nginx/error.log"

  api_code="$(pct exec "$CTID" -- curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${API_PORT}/api/health" 2>/dev/null || true)"
  [ "$api_code" = "200" ] && ok "HTTP /api/health = $api_code (Sync-API)" \
    || die "Sync-API antwortet nicht (HTTP ${api_code:-000})."

  # Der Proxy-Weg muss ebenfalls stehen (das nutzt der Browser).
  api_code="$(pct exec "$CTID" -- curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/api/health" 2>/dev/null || true)"
  [ "$api_code" = "200" ] && ok "HTTP /api/health via nginx = $api_code" \
    || warn "API über nginx antwortet mit ${api_code:-000} (Sync im Browser prüfen)."

  ok "Boot-Autostart:  $(pct config "$CTID" 2>/dev/null | awk -F': ' '/^onboot/{print $2}')"
  ok "CT-IP: $ip"
}

summary() {
  local ip="$1"
  header "Fertig"
  echo
  echo -e "${BOLD}  ${APP_TITLE}${NC}"
  echo -e "  ────────────────────────────────────────────────────────────"
  echo -e "  Web-UI        : ${GREEN}http://${ip}:${APP_PORT}${NC}"
  echo -e "  Sync-API      : http://${ip}:${APP_PORT}/api/health"
  echo -e "  Container     : CT ${CTID} (${CT_HOSTNAME}) · ${CT_CORES} vCPU · ${CT_RAM} MB RAM · ${CT_DISK} GB"
  echo -e "  Storage       : ${CT_STORAGE}"
  echo -e "  Autostart     : onboot=1, gardener.service enabled"
  echo
  if [ "$AUTH_ENABLE" -eq 1 ]; then
    echo -e "  ${BOLD}Zugangsschutz aktiv (Basic-Auth, Browser fragt beim Öffnen):${NC}"
    echo -e "    Benutzer : ${GREEN}${AUTH_USER}${NC}"
    echo -e "    Passwort : ${GREEN}${AUTH_PASS}${NC}"
    echo -e "  Im CT gesichert unter /root/gardener-auth.txt (0600)."
    echo
    echo -e "  ${BOLD}Sync zwischen Geräten:${NC}"
    echo -e "    Die App erkennt die Sync-API automatisch (gleiche Origin,"
    echo -e "    /api/health). Unter Einstellungen → Backend erscheint das Feld;"
    echo -e "    dort ${BOLD}/api${NC} eintragen. Der Browser meldet sich einmalig"
    echo -e "    mit Benutzer/Passwort an und schickt sie danach automatisch mit."
  else
    echo -e "  ${YELLOW}Kein Zugangsschutz – Web-UI und API sind im LAN offen.${NC}"
    echo -e "    Absichern: ${ONE_LINER} --update --auth"
    echo
    echo -e "  ${BOLD}Sync zwischen Geräten:${NC}"
    echo -e "    Die App erkennt die Sync-API automatisch (gleiche Origin,"
    echo -e "    /api/health). Unter Einstellungen → Backend → ${BOLD}/api${NC} eintragen."
  fi
  echo
  echo -e "  ${BOLD}Verwaltung:${NC}"
  echo -e "    Status    : ${ONE_LINER} --status"
  echo -e "    Update    : ${ONE_LINER} --update"
  echo -e "    Entfernen : ${ONE_LINER} --uninstall"
  echo -e "  ────────────────────────────────────────────────────────────"
  echo
}

# ---------- Modi ----------------------------------------------------------
do_install() {
  header "${APP_TITLE} – Neu-Installation"
  select_storage
  prepare_template
  [ -z "$CTID" ] && CTID="$(find_free_id)"
  [[ "$CTID" =~ ^[0-9]+$ ]] || die "Ungültige CT-ID: $CTID"

  info "CT-ID: $CTID · Hostname: $CT_HOSTNAME · ${CT_CORES} vCPU · ${CT_RAM} MB · ${CT_DISK} GB"
  info "Web-Port: $APP_PORT · Storage: $CT_STORAGE · Template: $CT_TEMPLATE"
  if [ "$ASSUME_YES" -eq 0 ]; then
    read -r -p "So installieren? [j/N] " ans
    [[ "$ans" =~ ^[jJyY]$ ]] || die "Abgebrochen."
  fi

  if pct status "$CTID" >/dev/null 2>&1; then
    local st; st="$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
    if [ "$st" != "running" ]; then
      warn "CT $CTID existiert bereits (Status: $st) – wird für saubere Installation entfernt."
      pct stop "$CTID" >/dev/null 2>&1 || true
      pct destroy "$CTID" --purge >/dev/null 2>&1 || pct destroy "$CTID" >/dev/null 2>&1 || true
    else
      die "CT $CTID läuft bereits. Andere ID wählen (--id N) oder --uninstall."
    fi
  fi

  header "Erstelle Container $CTID"
  pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${CT_TEMPLATE}" \
    --hostname "$CT_HOSTNAME" \
    --cores "$CT_CORES" \
    --memory "$CT_RAM" \
    --swap "$CT_RAM" \
    --rootfs "${CT_STORAGE}:${CT_DISK}" \
    --net0 "name=eth0,bridge=${CT_BRIDGE},ip=dhcp" \
    --nameserver "1.1.1.1 9.9.9.9" \
    --unprivileged "$CT_UNPRIVILEGED" \
    --features "nesting=1" \
    --onboot "$CT_ONBOOT" \
    --ostype "$CT_OS" \
    --description "${APP_TITLE} (React-PWA + Express/SQLite-Sync)" \
    --start 0 >>"$SETUP_LOG" 2>&1 || die "pct create fehlgeschlagen (Details: $SETUP_LOG)."

  # Grube 31a: create/start können Exit 0 trotz gescheitertem Spawn liefern,
  # UND der Start scheitert bei falscher Template-Arch selbst. Beide Pfade
  # müssen die Arch-Hypothese nennen, sonst sucht man am falschen Ende.
  if ! pct start "$CTID" >>"$SETUP_LOG" 2>&1; then
    err "pct start $CTID fehlgeschlagen (Details: $SETUP_LOG)."
    err "Häufigste Ursache: Template-Architektur ≠ Host-Architektur (Host: $(host_arch))."
    err "Gewähltes Template: $CT_TEMPLATE"
    err "Neuversuch mit korrektem Template/Arch:"
    echo "    pct destroy $CTID --purge && ${ONE_LINER}" >&2
    exit 1
  fi
  verify_ct_started "$CTID" || exit 1
  pct set "$CTID" --onboot "$CT_ONBOOT" >/dev/null 2>&1 || true
  ok "Container läuft."

  local ip
  ip="$(wait_ct_network "$CTID")" || die "CT bekam keine IP (DHCP? Bridge $CT_BRIDGE?)."
  ok "CT-IP: $ip"
  verify_ct_dns "$CTID" || die "DNS im CT ist defekt (siehe Ausgabe oben)."

  header "In-Container-Setup (Node-Build + nginx, dauert 2–5 Minuten)"
  run_inner
  persist_auth

  verify_installation "$ip"
  summary "$ip"
}

do_update() {
  header "${APP_TITLE} – Update"
  CTID="$(find_ct_id_by_hostname "$CT_HOSTNAME")" || die "Kein CT '$CT_HOSTNAME' gefunden. Nutze --id <N>."
  # Grube 10: pct exec auf gestopptem CT → Exit 255. Erst starten, dann IP holen.
  ensure_ct_running "$CTID"
  local ip; ip="$(get_ct_ip "$CTID")" || die "Keine IP für CT $CTID."
  read_back_auth
  # Ohne explizite Angabe gilt der bestehende Zustand (Auth bleibt wie er ist);
  # --auth/--auth-pass erzwingen neu gesetzte Werte.
  info "Update auf CT $CTID ($ip) – Upstream ${APP_REF:0:7} ..."
  run_inner
  persist_auth
  read_back_auth
  verify_installation "$ip"
  summary "$ip"
}

do_uninstall() {
  header "${APP_TITLE} – Entfernen"
  CTID="$(find_ct_id_by_hostname "$CT_HOSTNAME")" || die "Kein CT '$CT_HOSTNAME' gefunden. Nutze --id <N>."
  if [ "$ASSUME_YES" -eq 0 ]; then
    read -r -p "CT $CTID ($CT_HOSTNAME) wirklich entfernen? [j/N] " ans
    [[ "$ans" =~ ^[jJyY]$ ]] || die "Abgebrochen."
  fi
  pct stop "$CTID" >/dev/null 2>&1 || true
  if [ "$PURGE" -eq 1 ]; then
    pct destroy "$CTID" --purge || die "pct destroy --purge fehlgeschlagen."
  else
    pct destroy "$CTID" || die "pct destroy fehlgeschlagen (--purge für Reste)."
  fi
  ok "CT $CTID entfernt."
}

do_status() {
  header "${APP_TITLE} – Status"
  CTID="$(find_ct_id_by_hostname "$CT_HOSTNAME")" || die "Kein CT '$CT_HOSTNAME' gefunden. Nutze --id <N>."
  local st; st="$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
  info "CT $CTID ($CT_HOSTNAME): ${st:-unbekannt}"
  [ "$st" = "running" ] || { warn "Container gestoppt – für Details starten: pct start $CTID"; return 0; }
  local ip; ip="$(get_ct_ip "$CTID" 2>/dev/null || echo "?")"
  local svc; svc="$(pct exec "$CTID" -- systemctl is-active gardener 2>/dev/null | head -1 || true)"
  local ngx; ngx="$(pct exec "$CTID" -- systemctl is-active nginx 2>/dev/null | head -1 || true)"
  local http; http="$(pct exec "$CTID" -- curl -s -o /dev/null -w '%{http_code}' -L "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || true)"
  local api;  api="$(pct exec "$CTID" -- curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${API_PORT}/api/health" 2>/dev/null || true)"
  info "gardener.service: ${svc:-?}   nginx: ${ngx:-?}   HTTP /: ${http:-000}   /api/health: ${api:-000}"
  info "Web-UI: http://${ip}:${APP_PORT}"
  read_back_auth
  if [ "$AUTH_ENABLE" -eq 1 ]; then
    info "Basic-Auth: ${AUTH_USER} / ${AUTH_PASS}   (Datei: /root/gardener-auth.txt)"
  else
    info "Basic-Auth: nicht aktiv (offen im LAN)."
  fi
}

case "$MODE" in
  install)   do_install ;;
  update)    do_update ;;
  uninstall) do_uninstall ;;
  status)    do_status ;;
  *)         die "Unbekannter Modus: $MODE" ;;
esac
