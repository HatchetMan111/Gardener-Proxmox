#!/bin/bash
# =============================================================================
# Gardener – In-Container Setup
#
# Wird vom Host-Installer (install/gardener.sh) in den LXC gepusht und via
#   pct exec <id> -- env ... bash /root/gardener-inner.sh
# ausgeführt. Erwartet:
#   /root/gardener-assets/gardener.service            systemd-Unit
#   /root/gardener-assets/nginx-gardener.conf         nginx-Server-Block
#   /root/gardener-assets/nginx-security-headers.conf nginx-Header-Include
#
# Ergebnis:
#   /opt/gardener            App (Frontend-Build + Backend-Dist)
#   :8080                    nginx (statische PWA + /api/-Proxy)
#   :3001 (nur Loopback)     Express-Sync-API mit SQLite
# =============================================================================

set -Eeuo pipefail

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
err()  { echo -e "[FEHLER] $*" >&2; }
warn() { echo -e "[WARNUNG] $*" >&2; }

# Systemwurzeln überschreibbar (Harness läuft im User-Namespace, wo /etc
# nicht beschreibbar ist und /opt/* fremd gehört).
SYS_ETC="${SYS_ETC:-/etc}"
SYS_SYSTEMD="${SYS_SYSTEMD:-/etc/systemd/system}"
SYS_NGINX="${SYS_NGINX:-/etc/nginx}"
SYS_APT="${SYS_APT:-/etc/apt}"
LOG_DIR="${LOG_DIR:-/var/log}"
APT_LOG="${LOG_DIR}/gardener-apt.log"
: > "$APT_LOG" 2>/dev/null || true
trap 'echo "[FEHLER] Exit $? in Zeile $LINENO" >&2' ERR

# ---- Parameter (vom Host übergeben) ----------------------------------------
PORT="${PORT:-8080}"                 # nginx, öffentlich
API_PORT="${API_PORT:-3001}"         # Express, nur Loopback
APP_DIR="${APP_DIR:-/opt/gardener}"
APP_REPO="${APP_REPO:-https://github.com/mniedermaier/gardener.git}"
APP_REF="${APP_REF:-01341fb2badc3b85c383d57b291e67bb3cbb7fed}"
RUN_USER="${RUN_USER:-gardener}"
ASSET_DIR="${ASSET_DIR:-/root/gardener-assets}"

export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8 LC_ALL=C.UTF-8
# KEIN globales NODE_ENV=production: npm lässt damit alle devDependencies weg,
# und ohne vite/typescript scheitert `npm run build` (Live-Fall im echten
# Debian-13-Template: 373 statt 554 Pakete, tsc kennt vitest/vite nicht).
# Für den Build gilt development; die Laufzeit-Unit setzt NODE_ENV selbst.
export NODE_ENV=development

# PATH nur ERGÄNZEN (nie überschreiben). Wichtig:
#  - /usr/local/bin: npm aus dem Tarball landet dort
#  - /usr/sbin: nginx liegt dort, nicht in /usr/bin. Fehlt es im PATH, ist
#    `command -v nginx` falsch-negativ (Live-Fall im echten CT) und der
#    Installer bricht ab, obwohl nginx korrekt installiert wurde.
for _p in /usr/local/sbin /usr/local/bin /usr/sbin /sbin; do
  case ":${PATH:-}:" in
    *":$_p:"*) ;;
    *) export PATH="${PATH:-}${PATH:+:}$_p" ;;
  esac
done

# ---- apt-Helfer mit hartem Timeout und gezielter Fehlerausgabe -------------
# Zeigt den ECHTEN apt-Fehler. Bisheriger Fehler: der Filter kannte nur
# "E:"/"Depends:" – dpkg-Fehler (postinst, chown, subprocess) fielen durch,
# und `tail -6` zeigte dann nur Trigger-Zeilen (man-db, ca-certificates).
# Live-Fall: "Files were encountered while processing" war unsichtbar.
show_apt_failure() {
  local tag="$1" from_line="${2:-1}"
  err "apt-Install ($tag) fehlgeschlagen. Fehlerblock:"
  # 1) Die letzte "Errors were encountered"-Sektion samt der 20 Zeilen davor
  local errline
  errline="$(grep -n "Errors were encountered while processing" "$APT_LOG" 2>/dev/null | tail -1 | cut -d: -f1)"
  if [ -n "$errline" ]; then
    local start=$(( errline > 20 ? errline - 20 : 1 ))
    sed -n "${start},\$p" "$APT_LOG" >&2
  fi
  # 2) Alle dpkg-/chown-/policy-/Unpack-Fehler (unabhängig von der Sektion)
  err "--- alle Fehlerzeilen im Lauf ---"
  grep -nE "^(dpkg: error|dpkg: warning: |E: |chown: |ln: |invoke-rc\.d|update-rc\.d|.*post-installation script|.*subprocess returned error)" \
    "$APT_LOG" | tail -n 25 >&2 || true
  # 3) Der Abschnitt ab dem letzten Installationsstart (falls kein "Errors were")
  if [ -z "$errline" ]; then
    err "--- Ausgabe ab letztem Installationsstart ---"
    tail -n "+${from_line}" "$APT_LOG" | tail -n 40 >&2 || true
  fi
  return 1
}

# Sind ALLE genannten Pakete wirklich konfiguriert? (dpkg-Status "ii")
# apt-get liefert in Containern gelegentlich Exit != 0, obwohl jedes Paket
# sauber konfiguriert wurde – z. B. wenn ein Trigger-Script (ca-certificates,
# man-db, gpg-agent) mit einem Warn-Exit endet oder ein postinst auf ein
# fehlendes Gerät trifft. Live gesehen: "Setting up nodejs … Processing
# triggers for man-db" und keine einzige Fehlerzeile, trotzdem Exit 100.
apt_pkgs_installed() {
  local p st
  for p in "$@"; do
    # Nur "ii" (installiert + konfiguriert) zählt; "iU"/"iF" sind halbfertig.
    st="$(dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null || true)"
    [ "${st:0:2}" = "ii" ] || return 1
  done
  return 0
}

apt_run() {
  local tag="$1"; shift
  local pkgs=("$@")
  local log_start=$(( $(wc -l < "$APT_LOG" 2>/dev/null || echo 0) + 1 ))
  log "apt: $tag ..."
  # --force-confdef/confold: ohne sie kann dpkg bei geänderten Conffiles
  # interaktiv fragen und im pct-exec (kein TTY) stumm hängen.
  if run_with_heartbeat "apt: $tag" \
      timeout 900 apt-get install -y -qq --no-install-recommends \
      -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 \
      -o DPkg::Options::=--force-confdef -o DPkg::Options::=--force-confold \
      -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 \
      -o Acquire::Retries=3 "${pkgs[@]}" >>"$APT_LOG" 2>&1; then
    return 0
  fi
  # Exit != 0 heißt NICHT automatisch "fehlgeschlagen": den echten Zustand
  # prüfen. Erst wenn Pakete wirklich fehlen/halb sind, ist es ein Fehler.
  dpkg --configure -a >>"$APT_LOG" 2>&1 || true
  if apt_pkgs_installed "${pkgs[@]}"; then
    warn "apt meldete Exit != 0, aber alle Pakete sind konfiguriert (${tag}) – weiter."
    return 0
  fi
  show_apt_failure "$tag" "$log_start"
  return 1
}

# Repariert halb-konfigurierte Pakete (typisch nach abgebrochenem Lauf) und
# erzwingt die Konfiguration. Ohne das bleibt ein CT dauerhaft im Zustand
# "iF" (installiert, nicht konfiguriert) und jeder weitere apt-Lauf scheitert.
apt_repair() {
  local tag="$1"
  local broken
  broken="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null \
    | awk '$1 ~ /^.F/ {print $2}' | tr '\n' ' ')"
  [ -n "$broken" ] || return 0
  warn "Pakete nicht konfiguriert: $broken – repariere (apt-get -f install) ..."
  timeout 600 apt-get install -y -qq -f -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 >>"$APT_LOG" 2>&1 || true
  timeout 600 dpkg --configure -a >>"$APT_LOG" 2>&1 || true
  broken="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null \
    | awk '$1 ~ /^.F/ {print $2}' | tr '\n' ' ')"
  if [ -n "$broken" ]; then
    err "Reparatur ($tag) unvollständig; weiter defekt: $broken"
    show_apt_failure "$tag"
    return 1
  fi
  ok_apt "Pakete repariert: $(echo "$tag" | head -c 40)"
  return 0
}
ok_apt() { log "OK: $*"; }

# Zeigt bei langen, stummen Schritten (apt, npm ci) alle 15 s, dass gearbeitet
# wird. Sonst ist ein laufender Build nicht von einem Hänger zu unterscheiden –
# genau der Eindruck, der aus CT 101 gemeldet wurde ("hängt hier schon länger").
# Grube 9: kein `pkill -f` (matcht die eigene Shell) – PID-basiert aufräumen.
HB_PID=""
# WICHTIG (Grube 1): die Funktion darf NIE mit einem fehlgeschlagenen Test
# enden – unter `set -e` bricht der Aufrufer dann sofort ab. Deshalb ein
# explizites `return 0` am Ende.
hb_stop() {
  if [ -n "${HB_PID:-}" ]; then
    kill "$HB_PID" 2>/dev/null || true
    wait "$HB_PID" 2>/dev/null || true
    HB_PID=""
  fi
  return 0
}
trap 'hb_stop' EXIT

run_with_heartbeat() {
  local label="$1"; shift
  local start=$SECONDS rc
  hb_stop
  ( _t0=$SECONDS; while :; do
      sleep 15
      printf '[%s]   ... %s läuft noch (%ds)\n' \
        "$(date '+%H:%M:%S')" "$label" "$(( SECONDS - _t0 ))"
    done ) &
  HB_PID=$!
  "$@"
  rc=$?
  hb_stop
  local dur=$(( SECONDS - start ))
  if [ "$dur" -ge 10 ]; then log "   $label fertig (${dur}s)"; fi
  return "$rc"
}

# ---- Assets prüfen (vom Host gepusht) -------------------------------------
for _f in gardener.service nginx-gardener.conf nginx-security-headers.conf; do
  [ -f "$ASSET_DIR/$_f" ] || { err "Asset fehlt: $ASSET_DIR/$_f (Host-Push unvollständig)."; exit 1; }
done
log "Deploy-Assets vollständig: $ASSET_DIR"

# ---- Basis-Pakete ---------------------------------------------------------
log "=== Basis-Pakete ==="
log "apt: Basis-Pakete (nginx, gnupg, curl, git) ..."
timeout 300 apt-get update -qq \
  -o APT::Sandbox::User=root \
  -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 \
  -o Acquire::Retries=3 >>"$APT_LOG" 2>&1 || warn "apt-get update mit Problemen (weiter)"

# Zwei Dinge, die in echten Debian-13-CTs Zeit gekostet haben:
#
# 1) `npm` NICHT aus apt. Das Debian-Paket zieht ~340 weitere node-*-Pakete
#    (webpack, jest, babel, eslint …). Gemessen im echten PVE-Template:
#    410 statt 70 Pakete, mehrere Minuten. Stattdessen Node 22 von NodeSource –
#    das Paket bringt npm 10.9.2 selbst mit.
#
# 2) `python3 make g++` nur als FALLBACK. Mit Node 22 hat better-sqlite3 ein
#    fertiges Prebuild für ABI 127 und lädt es in ~5 s; ein Compiler wird nicht
#    gebraucht. Mit Node 20 (ABI 115) existiert KEIN Prebuild → es würde aus
#    dem Quellcode übersetzt, was Compiler + Zeit + Fehlerfläche bedeutet.
#
# 3) nginx' postinst macht chown auf /var/log/nginx UND auf access.log/error.log.
#    Scheitert eines, bleibt dpkg im Zustand "iF" und JEDER weitere apt-Lauf
#    bricht ab – mit einer Meldung, die wie Trigger-Rauschen aussieht.
#    Fix: Verzeichnis + Logdateien + dpkg-statoverride vorab anlegen.
# Der Pfad MUSS /var/log/nginx sein: der postinst von nginx-common kennt nur
# diesen. Ein umgebogener Pfad (frühere Harness-Idee) verhindert, dass der
# statoverride greift, und der chown scheitert wieder. Im Harness (User-
# Namespace) schlägt mkdir fehl – dann wird nur gewarnt und weitergemacht.
prepare_nginx_postinst() {
  local dir="/var/log/nginx"
  if ! mkdir -p "$dir" 2>/dev/null; then
    warn "Konnte $dir nicht anlegen (kein Schreibrecht – im echten CT unkritisch)."
    return 0
  fi
  dpkg-statoverride --add root adm 0755 "$dir" >/dev/null 2>&1 || true
  local f
  for f in access.log error.log; do
    [ -e "$dir/$f" ] || : > "$dir/$f" 2>/dev/null || true
  done
  chmod 0640 "$dir/access.log" "$dir/error.log" 2>/dev/null || true
  dpkg-statoverride --add www-data adm 0640 "$dir/access.log" >/dev/null 2>&1 || true
  dpkg-statoverride --add www-data adm 0640 "$dir/error.log" >/dev/null 2>&1 || true
}
prepare_nginx_postinst

# Plattenplatz: Build braucht ~1,5 GB (node_modules + dist + Backend).
_avail_mb="$(df -Pm / 2>/dev/null | awk 'NR==2 {print $4}')"
if [ -n "${_avail_mb:-}" ] && [ "$_avail_mb" -lt 2500 ]; then
  warn "Nur ${_avail_mb} MB frei auf / – der Build braucht ~1,5 GB."
fi

# Basis-Pakete OHNE nodejs/npm – die kommen aus NodeSource (siehe unten).
apt_run "basis-pakete" ca-certificates curl git nginx gnupg \
  || {
    warn "apt-Install mit Fehlern – repariere und versuche es erneut."
    apt_repair "basis-pakete" || true
    apt_run "basis-pakete (Retry)" ca-certificates curl git nginx gnupg \
      || { err "Basis-Pakete fehlen – Setup nicht möglich."; exit 1; }
  }

# gnupg ist ein Meta-Paket ohne eigenes Binary – auf gpg prüfen.
for _bin in curl git nginx gpg; do
  command -v "$_bin" >/dev/null 2>&1 || { err "Essenzielles Binary fehlt: $_bin"; exit 1; }
done
log "Basis-Pakete OK (nginx $(nginx -v 2>&1 | sed 's|.*/||'))"

# ---- Node 22 von NodeSource (bringt npm mit, ABI-127-Prebuilds) -----------
node_ok() {
  command -v node >/dev/null 2>&1 || return 1
  local v major minor
  v="$(node -v 2>/dev/null | sed 's/^v//')"
  major="${v%%.*}"; minor="$(echo "$v" | cut -d. -f2)"
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  if [ "$major" -eq 20 ]; then [ "$minor" -ge 19 ] && return 0; return 1; fi
  [ "$major" -eq 21 ] && return 1
  if [ "$major" -ge 22 ]; then
    [ "$major" -gt 22 ] && return 0
    [ "$minor" -ge 12 ] && return 0
  fi
  return 1
}

# Bevorzugt: echtes Node >=22 (Prebuilds für better-sqlite3). Debian-13 hat nur
# 20.19.2 – damit müsste better-sqlite3 aus dem Quellcode kompiliert werden.
node22_ok() {
  command -v node >/dev/null 2>&1 || return 1
  local major; major="$(node -v 2>/dev/null | sed 's/^v//' | cut -d. -f1)"
  [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -ge 22 ]
}

if ! node22_ok; then
  log "Node 22 einrichten (NodeSource, Debian-Paket = baseline-sicher) ..."
  log "apt: GPG-Key + NodeSource-Repo, dann nodejs 22 ..."
  mkdir -p "${SYS_APT}/keyrings"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 120 \
    https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    -o "${SYS_APT}/keyrings/nodesource.asc" \
    || { err "NodeSource-GPG-Key nicht ladbar."; exit 1; }
  echo "deb [signed-by=${SYS_APT}/keyrings/nodesource.asc] https://deb.nodesource.com/node_22.x nodistro main" \
    > "${SYS_APT}/sources.list.d/nodesource.list"
  timeout 300 apt-get update -qq -o APT::Sandbox::User=root >>"$APT_LOG" 2>&1 || true
  apt_run "nodejs-22 (NodeSource)" nodejs || true
  # Nicht dem apt-Exit vertrauen: das Binary muss da sein und >=22 liefern.
  if ! node22_ok; then
    err "Node 22 nach NodeSource-Install nicht aktiv (node: $(node -v 2>/dev/null || echo fehlt))."
    err "Prüfen: dpkg -l nodejs ; node -v ; apt-get install -y nodejs"
    show_apt_failure "nodejs-22 (NodeSource)"
    exit 1
  fi
fi

node_ok || {
  err "Node.js erfüllt die Anforderungen nicht (node $(node -v 2>/dev/null || echo fehlt))."
  err "Nötig: ^20.19.0 oder >=22.12.0 (Vite 8)."
  exit 1
}
NODE_MAJOR="$(node -v | sed 's/^v//' | cut -d. -f1)"

# npm prüfen; nur wenn NodeSource keins mitbrachte, als Tarball nachziehen.
install_npm() {
  if command -v npm >/dev/null 2>&1; then
    local v; v="$(npm -v 2>/dev/null || echo '')"
    if [ -n "$v" ]; then log "npm vorhanden: $v"; return 0; fi
  fi
  log "npm: installiere offizielles Tarball ${NPM_VERSION} ..."
  local tgz=/tmp/npm-${NPM_VERSION}.tgz
  local url="https://registry.npmjs.org/npm/-/npm-${NPM_VERSION}.tgz"
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 \
    "$url" -o "$tgz" || { err "npm-Download fehlgeschlagen: $url"; return 1; }
  if [ -n "${NPM_SHA256:-}" ]; then
    local got; got="$(sha256sum "$tgz" | awk '{print $1}')"
    [ "$got" = "$NPM_SHA256" ] || { err "npm-SHA256 falsch: $got != $NPM_SHA256"; return 1; }
  fi
  rm -rf /usr/local/lib/node_modules/npm
  mkdir -p /usr/local/lib/node_modules
  tar -xzf "$tgz" -C /usr/local/lib/node_modules || { err "npm-Entpacken fehlgeschlagen."; return 1; }
  rm -rf /usr/local/lib/node_modules/npm
  mv /usr/local/lib/node_modules/package /usr/local/lib/node_modules/npm
  ln -sf /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm
  ln -sf /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx
  chmod +x /usr/local/lib/node_modules/npm/bin/*.js
  rm -f "$tgz"
  command -v npm >/dev/null 2>&1 || { err "npm nach Installation nicht im PATH."; return 1; }
  return 0
}

NPM_VERSION="${NPM_VERSION:-10.9.2}"
NPM_SHA256="${NPM_SHA256:-5cd1e5ab971ea6333f910bc2d50700167c5ef4e66da279b2a3efc874c6b116e4}"
export PATH="/usr/local/bin:${PATH}"
install_npm || { err "npm fehlt – Build nicht möglich."; exit 1; }
log "node: $(node -v)   npm: $(npm -v)"

# Compiler nur als Fallback für den unwahrscheinlichen Fall, dass ein Prebuild
# fehlt (z. B. exotische Architektur). Kostet ~200 MB, daher nicht default.
if [ "${GARDENER_FORCE_BUILD_TOOLS:-0}" = "1" ] || [ "$NODE_MAJOR" -lt 22 ]; then
  log "Compiler-Fallback: python3 make g++ (Node ${NODE_MAJOR}) ..."
  apt_run "build-tools" python3 make g++ || warn "Build-Tools nicht installierbar (Prebuild sollte reichen)."
fi

# ---- Node: Version prüfen, nur bei Bedarf NodeSource ----------------------
# Vite 8 verlangt Node ^20.19.0 || >=22.12.0, better-sqlite3 v12 unterstützt
# 20.x/22.x/... Debian 13 liefert 20.19.2 → passt. Bleibt apt-first, weil
# Debian-Pakete baseline-kompatibel sind (nodejs.org-x64-Binaries brauchen
# x86-64-v2 und sterben auf älteren PVE-CPUs stumm).
node_ok() {
  command -v node >/dev/null 2>&1 || return 1
  local v major minor
  v="$(node -v 2>/dev/null | sed 's/^v//')"
  major="${v%%.*}"
  minor="$(echo "$v" | cut -d. -f2)"
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  if [ "$major" -eq 20 ]; then [ "$minor" -ge 19 ] && return 0; return 1; fi
  if [ "$major" -eq 21 ]; then return 1; fi
  if [ "$major" -ge 22 ]; then
    [ "$major" -gt 22 ] && return 0
    [ "$minor" -ge 12 ] && return 0
    return 1
  fi
  return 1
}

if ! node_ok; then
  warn "node $(node -v 2>/dev/null || echo fehlt) ist zu alt für Vite 8 – richte NodeSource ein."
  apt_run "gnupg" gnupg ca-certificates || true
  # NodeSource liefert Debian-Pakete (baseline-sicher, kein v2-Binary).
  mkdir -p "${SYS_APT}/keyrings"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 120 \
    https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    -o "${SYS_APT}/keyrings/nodesource.asc" \
    || { err "NodeSource-GPG-Key nicht ladbar."; exit 1; }
  echo "deb [signed-by=${SYS_APT}/keyrings/nodesource.asc] https://deb.nodesource.com/node_22.x nodistro main" \
    > "${SYS_APT}/sources.list.d/nodesource.list"
  timeout 300 apt-get update -qq -o APT::Sandbox::User=root >>"$APT_LOG" 2>&1 || true
  apt_run "nodesource-nodejs" nodejs || { err "NodeSource-Nodejs-Install fehlgeschlagen."; exit 1; }
fi

node_ok || {
  err "Node.js erfüllt die Anforderungen nicht (node $(node -v 2>/dev/null || echo fehlt))."
  err "Nötig: ^20.19.0 oder >=22.12.0 (Vite 8)."
  exit 1
}
log "node: $(node -v)   npm: $(npm -v)"

# ---- Benutzer ------------------------------------------------------------
if ! id "$RUN_USER" >/dev/null 2>&1; then
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$RUN_USER"
  log "Systembenutzer $RUN_USER angelegt."
fi

# ---- App-Quelle (gepinnter Commit) ---------------------------------------
log "=== App-Code (${APP_REPO} @ ${APP_REF:0:7}) ==="
mkdir -p "$APP_DIR"
if [ -d "$APP_DIR/.git" ]; then
  git -C "$APP_DIR" remote set-url origin "$APP_REPO"
  git -C "$APP_DIR" fetch --depth 1 origin "$APP_REF" >>"$APT_LOG" 2>&1 \
    || { err "git fetch $APP_REF fehlgeschlagen."; tail -n 10 "$APT_LOG" >&2 || true; exit 1; }
else
  rm -rf "$APP_DIR"
  git clone --filter=blob:none --no-checkout "$APP_REPO" "$APP_DIR" >>"$APT_LOG" 2>&1 \
    || { err "git clone fehlgeschlagen."; tail -n 10 "$APT_LOG" >&2 || true; exit 1; }
  git -C "$APP_DIR" fetch --depth 1 origin "$APP_REF" >>"$APT_LOG" 2>&1 \
    || { err "git fetch $APP_REF fehlgeschlagen."; tail -n 10 "$APT_LOG" >&2 || true; exit 1; }
fi
git -C "$APP_DIR" checkout -q --detach "$APP_REF" >>"$APT_LOG" 2>&1 \
  || { err "git checkout $APP_REF fehlgeschlagen."; tail -n 10 "$APT_LOG" >&2 || true; exit 1; }
HEAD_SHA="$(git -C "$APP_DIR" rev-parse HEAD)"
[ "$HEAD_SHA" = "$APP_REF" ] || { err "HEAD ($HEAD_SHA) ≠ Pin ($APP_REF)."; exit 1; }
log "App bei $HEAD_SHA"

# ---- Upstream-Kompatibilitätspatches an die Debian-Node-Version -----------
# better-sqlite3@13 verlangt Node >=22 und segfaultet unter Node 20 (Exit 139).
# v12.11.x unterstützt 20.x/22.x/24.x und hat dieselbe API.
# Ab hier relative Pfade (backend/package.json) – cwd muss die App sein.
cd "$APP_DIR" || { err "cd $APP_DIR fehlgeschlagen."; exit 1; }
# better-sqlite3 bleibt auf der Upstream-Version (^13.x). Mit Node >=22 gibt es
# dafür ein fertiges Prebuild (ABI 127) – kein Patch, keine Kompilierung.
# Nur bei einem Fallback auf Node 20 wäre der Patch auf ^12.11.1 nötig (dort
# existiert kein ABI-115-Prebuild); das deckt der Compiler-Fallback ab.
if [ "${NODE_MAJOR:-0}" -lt 22 ]; then
  log "=== Patch: better-sqlite3 auf ^12.11.1 (Node-20-Fallback) ==="
  node -e '
  const fs = require("fs");
  const f = "backend/package.json";
  const j = JSON.parse(fs.readFileSync(f, "utf8"));
  const before = j.dependencies["better-sqlite3"];
  j.dependencies["better-sqlite3"] = "^12.11.1";
  fs.writeFileSync(f, JSON.stringify(j, null, 2) + "\n");
  console.log("better-sqlite3: " + before + " -> ^12.11.1");
  ' || { err "Patch von backend/package.json fehlgeschlagen."; exit 1; }
  rm -f "$APP_DIR/backend/package-lock.json"
fi

# Die API soll ausschließlich auf Loopback lauschen (nginx proxyt intern).
if grep -q 'app.listen(PORT, () =>' "$APP_DIR/backend/src/index.ts"; then
  sed -i 's/app\.listen(PORT, () =>/app.listen(PORT, "127.0.0.1", () =>/' "$APP_DIR/backend/src/index.ts"
  log "Patch: API bindet auf 127.0.0.1:${API_PORT}"
elif grep -q 'app.listen(PORT, "127.0.0.1"' "$APP_DIR/backend/src/index.ts"; then
  log "Patch: API-Bind bereits auf Loopback (idempotent)"
else
  warn "Listen-Aufruf nicht erkannt – API bindet evtl. auf 0.0.0.0:${API_PORT}."
  warn "Der Port ist nur im CT erreichbar; Sync läuft trotzdem über nginx :${PORT}."
fi

# ---- Frontend bauen ------------------------------------------------------
log "=== Frontend bauen (React 19 + Vite 8) ==="
log "npm ci: ~550 Pakete (dauert 1–3 Minuten, Ausgabe folgt) ..."
cd "$APP_DIR"
NODE_ENV=development
export NODE_OPTIONS="${NODE_OPTIONS:-} --max-old-space-size=1536"
if ! run_with_heartbeat "npm ci (Frontend)" \
     timeout 1200 npm ci --include=dev --no-audit --no-fund >>"$APT_LOG" 2>&1; then
  warn "npm ci fehlgeschlagen – versuche npm install:"
  timeout 1200 npm install --include=dev --no-audit --no-fund --fetch-timeout=60000 --fetch-retries=3 \
    >>"$APT_LOG" 2>&1 || { err "npm install (Frontend) fehlgeschlagen."; tail -n 20 "$APT_LOG" >&2 || true; exit 1; }
fi
# TypeScript 7 liefert seinen Compiler als optionalDependency
# (@typescript/typescript-linux-x64). Fehlt die (npm-Omit/Registry-Problem),
# scheitert `tsc -b` mit "Unable to resolve @typescript/typescript-linux-x64".
# Deshalb vor dem Build prüfen und einmal gezielt nachinstallieren.
if [ ! -d "$APP_DIR/node_modules/@typescript/typescript-linux-x64" ]; then
  warn "TypeScript-7-Plattformpaket fehlt – installiere es nach."
  timeout 600 npm install --no-save --no-audit --no-fund \
    @typescript/typescript-linux-x64 >>"$APT_LOG" 2>&1 \
    || warn "Nachinstallation fehlgeschlagen (Build versucht es trotzdem)."
fi

log "npm run build (tsc -b && vite build) ..."
if ! run_with_heartbeat "Vite-Build" \
     timeout 1200 npm run build >>"$APT_LOG" 2>&1; then
  err "Frontend-Build fehlgeschlagen. Letzte Zeilen:"
  # Gezielt die Ursache statt der letzten npm-Notice-Zeilen
  grep -nE "error TS|Error:|error:|Cannot find|Unable to resolve|ENOSPC|out of memory" \
    "$APT_LOG" | tail -n 15 >&2 || true
  tail -n 15 "$APT_LOG" >&2 || true
  exit 1
fi
[ -f "$APP_DIR/dist/index.html" ] || { err "dist/index.html fehlt nach dem Build."; exit 1; }
[ -d "$APP_DIR/dist/locales" ] || warn "dist/locales fehlt – Sprachdateien (de/en/es/fr) könnten 404 liefern."
du -sh "$APP_DIR/dist" | awk '{print "dist: " $1}'
# Build-Abhängigkeiten werden zur Laufzeit nicht gebraucht (~500 MB gespart).
rm -rf "$APP_DIR/node_modules"

# ---- Backend bauen -------------------------------------------------------
log "=== Backend bauen (Express 5 + SQLite) ==="
log "npm install (Backend, better-sqlite3-Prebuild) ..."
cd "$APP_DIR/backend"
# Backend braucht keine devDependencies für den Build (tsc kommt mit), aber
# --ignore-scripts ist entscheidend (better-sqlite3-Prebuild statt node-gyp).
NODE_ENV=development
# better-sqlite3 v13 bringt fertige Prebuilds im Tarball MIT (prebuilds/
# linux-x64.node) und deklariert gypfile:false. Trotzdem ruft npm wegen der
# mitgelieferten binding.gyp gern `node-gyp rebuild` auf – das braucht
# Compiler + Node-Header und scheitert in CTs typisch an fchown/EINVAL.
# --ignore-scripts verhindert den Aufruf; der Prebuild wird direkt genutzt.
# (Im echten Debian-13-Template verifiziert: 92 Pakete, 1 s, sqlite OK.)
if ! run_with_heartbeat "npm install (Backend)" \
     timeout 1200 npm install --ignore-scripts --no-audit --no-fund >>"$APT_LOG" 2>&1; then
  warn "npm install --ignore-scripts fehlgeschlagen – Retry mit Build-Tools."
  timeout 600 apt-get install -y -qq --no-install-recommends -o APT::Sandbox::User=root \
    python3 make g++ >>"$APT_LOG" 2>&1 || true
  timeout 1200 npm install --no-audit --no-fund >>"$APT_LOG" 2>&1 || {
    err "npm install (Backend) fehlgeschlagen. Letzte Zeilen:"
    grep -E "npm error|gyp ERR|prebuild" "$APT_LOG" | tail -n 20 >&2 || true
    tail -n 10 "$APT_LOG" >&2 || true
    exit 1
  }
fi
# Native Modul-Prüfung VOR dem tsc-Lauf: ein fehlendes prebuild würde sonst
# erst beim Service-Start auffallen (Segfault/Exit 139 ist schwer zu deuten).
node -e 'const D=require("better-sqlite3"); const d=new D(":memory:"); d.exec("create table t(x)"); console.log("better-sqlite3 " + require("better-sqlite3/package.json").version + " OK")' \
  || { err "better-sqlite3 lädt nicht (Native-Build/Prebuild defekt)."; exit 1; }
if ! run_with_heartbeat "tsc (Backend)" \
     timeout 600 npx tsc >>"$APT_LOG" 2>&1; then
  err "Backend-tsc fehlgeschlagen. Letzte Zeilen:"
  tail -n 25 "$APT_LOG" >&2 || true
  exit 1
fi
[ -f "$APP_DIR/backend/dist/index.js" ] || { err "backend/dist/index.js fehlt."; exit 1; }
# Dev-Abhängigkeiten (tsx, typescript, @types) zur Laufzeit entfernen.
npm prune --omit=dev --no-audit --no-fund >>"$APT_LOG" 2>&1 || warn "npm prune übersprungen."
log "Backend gebaut."

# ---- Rechte + Datenverzeichnis -------------------------------------------
# dist liest nginx als www-data -> world-readable; data schreibt nur die App.
# chown auf root darf scheitern (z. B. User-Namespace im Test) – entscheidend
# ist der Modus, nicht der Besitzer.
install -d -m 755 "$APP_DIR/dist"
chown root:root "$APP_DIR/dist" 2>/dev/null || true
install -d -m 750 -o "$RUN_USER" -g "$RUN_USER" "$APP_DIR/data" 2>/dev/null || install -d -m 750 "$APP_DIR/data"
chmod -R a+rX "$APP_DIR/dist"
chown -R "$RUN_USER:$RUN_USER" "$APP_DIR/data" 2>/dev/null || true
# Code liest nur: root besitzt, Gruppe darf lesen (Unit läuft als $RUN_USER).
chown -R root:"$RUN_USER" "$APP_DIR/backend" 2>/dev/null || true
chmod -R g+rX,o-rwx "$APP_DIR/backend"

# ---- Konfiguration -------------------------------------------------------
cat > "${SYS_ETC}/gardener.env" <<ENVEOF
NODE_ENV=production
PORT=${API_PORT}
DB_PATH=${APP_DIR}/data/gardener.db
ENVEOF
chown root:"$RUN_USER" "${SYS_ETC}/gardener.env" 2>/dev/null || true
chmod 640 "${SYS_ETC}/gardener.env"
log "Konfiguration: ${SYS_ETC}/gardener.env"

# ---- systemd-Unit --------------------------------------------------------
install -d -m 755 "$SYS_SYSTEMD"
install -m 644 "$ASSET_DIR/gardener.service" "$SYS_SYSTEMD/gardener.service"
systemctl daemon-reload
systemctl enable gardener.service >/dev/null 2>&1 || true
systemctl restart gardener.service
log "gardener.service gestartet."

# ---- nginx ---------------------------------------------------------------
install -d -m 755 "$SYS_NGINX" "$SYS_NGINX/sites-available" "$SYS_NGINX/sites-enabled"
install -m 644 "$ASSET_DIR/nginx-security-headers.conf" "$SYS_NGINX/gardener-security-headers.conf"
install -m 644 "$ASSET_DIR/nginx-gardener.conf" "$SYS_NGINX/sites-available/gardener.conf"

# Optionaler Zugriffsschutz (--auth): Basic-Auth vor der GESAMTEN Seite.
# Bewusst nginx statt GARDENER_TOKEN: der Browser kann keinen Bearer-Token
# setzen (Upstream-Frontend hat kein Token-Feld), Basic-Auth dagegen schickt
# er nach dem Login-Dialog automatisch bei jedem same-origin fetch mit.
if [ "${AUTH_ENABLE:-0}" = "1" ]; then
  command -v htpasswd >/dev/null 2>&1 || apt_run "apache2-utils" apache2-utils || {
    err "htpasswd (apache2-utils) nicht installierbar – Basic-Auth nicht möglich."; exit 1; }
  mkdir -p "$SYS_NGINX/gardener-auth"
  htpasswd -bc "$SYS_NGINX/gardener-auth/htpasswd" "$AUTH_USER" "$AUTH_PASS" >/dev/null 2>&1 \
    || { err "htpasswd konnte die Zugangsdatei nicht schreiben."; exit 1; }
  chmod 640 "$SYS_NGINX/gardener-auth/htpasswd"
  chown root:www-data "$SYS_NGINX/gardener-auth/htpasswd" 2>/dev/null || true
  python3 - <<'PYEOF'
import os, re
p = os.path.join(os.environ["SYS_NGINX"], "sites-available", "gardener.conf")
src = open(p).read()
if "auth_basic_user_file" in src:
    raise SystemExit(0)              # idempotent: schon vorhanden
htpasswd = os.path.join(os.environ["SYS_NGINX"], "gardener-auth", "htpasswd")
block = ('    auth_basic "Gardener";\n'
         '    auth_basic_user_file ' + htpasswd + ';\n')
# Direkt VOR der ersten serverweiten Header-Include-Zeile einfügen
# (auth_basic gilt dann auch für den proxied /api/-Block, denn nginx prüft
# die Authentifizierung vor dem Proxy-Pass).
pattern = re.compile(r'^(\s*include\s+\S*gardener-security-headers\.conf;[ \t]*)$', re.M)
src_new, n = pattern.subn(lambda m: block + m.group(1), src, count=1)
if n != 1:
    raise SystemExit("Include-Zeile nicht gefunden")
open(p, "w").write(src_new)
PYEOF
  grep -q 'auth_basic_user_file' "$SYS_NGINX/sites-available/gardener.conf" \
    || { err "Basic-Auth-Block konnte nicht eingefügt werden."; exit 1; }
  log "Basic-Auth aktiv (Benutzer: ${AUTH_USER})."
else
  log "Kein Zugriffsschutz (LAN-Modus). Optional: --auth beim Installer."
fi
ln -sf "$SYS_NGINX/sites-available/gardener.conf" "$SYS_NGINX/sites-enabled/gardener.conf"
# Debian-Default-Seite belegt sonst Port 80 mit einer Fremdseite; für Gardener
# irrelevant, aber bei knappen Ressourcen unnötig – nur deaktivieren, wenn sie
# die Standard-Datei ist (keine Nutzerkonfiguration zerstören).
if [ -L "$SYS_NGINX/sites-enabled/default" ]; then
  rm -f "$SYS_NGINX/sites-enabled/default"
  log "Debian-Default-Site deaktiviert."
fi
# nginx-Syntaxprüfung: eine Site-Config ist KEIN vollständiges Config-File
# (kein events{}/http{}), `nginx -t -c <site>` scheitert deshalb immer mit
# "server directive is not allowed here". Wir bauen für den Test ein minimales
# Wrapper-File mit http{}-Kontext und prüfen damit nur unsere Site.
_ngx_test="/tmp/gardener-nginx-test.conf"
# mime.types liegt paketbedingt in /etc/nginx, nicht zwingend in SYS_NGINX.
_ngx_mime="${SYS_NGINX}/mime.types"
[ -f "$_ngx_mime" ] || _ngx_mime="/etc/nginx/mime.types"
{
  echo "events { worker_connections 64; }"
  echo "http {"
  [ -f "$_ngx_mime" ] && echo "  include ${_ngx_mime};"
  echo "  include ${SYS_NGINX}/sites-available/gardener.conf;"
  echo "}"
} > "$_ngx_test"
_ngx_out="$(nginx -t -c "$_ngx_test" 2>&1 || true)"
if ! printf '%s\n' "$_ngx_out" | grep -q "syntax is ok"; then
  err "nginx-Config ungültig (Site-Block):"
  printf '%s\n' "$_ngx_out" | tail -n 15 >&2
  exit 1
fi
# "syntax is ok" + anschließender chown-Fehler = Rechteproblem der Umgebung,
# kein Config-Problem (tritt z. B. in User-Namespaces auf, die fremde UIDs
# nicht mappen können). Nur ein fehlendes "syntax is ok" ist ein echter Fehler.
if printf '%s\n' "$_ngx_out" | grep -qE "chown\(.*failed"; then
  warn "nginx -t: Syntax ok, aber chown auf temp-path scheitert (Umgebung/Rechte)."
  warn "Im echten CT mit root-CAP_CHOWN unkritisch; Start wird versucht."
fi
rm -f "$_ngx_test"
# Der Gesamttest kann zusätzlich an temp-path/chown-Rechten scheitern; das ist
# kein Config-Fehler unserer Site, sondern ein Rechteproblem des Dienstes.
if ! nginx -t >>"$APT_LOG" 2>&1; then
  warn "nginx -t (Gesamtkonfiguration) meldet ein Problem – meist temp-path/chown:"
  nginx -t 2>&1 | grep -E "emerg|warn" | tail -n 5 >&2 || true
  warn "Syntax unserer Site ist gültig; Start wird trotzdem versucht."
fi
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx
log "nginx neu gestartet (Port ${PORT})."

# ---- Health-Poll ---------------------------------------------------------
log "=== Health-Poll ==="
api_ok=0 web_ok=0
for _i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${API_PORT}/api/health" 2>/dev/null || true)"
  [ "$code" = "200" ] && api_ok=1
  wcode="$(curl -s -o /dev/null -w '%{http_code}' -L "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
  [ "$wcode" = "200" ] && web_ok=1
  if [ "$api_ok" = 1 ] && [ "$web_ok" = 1 ]; then
    log "API /api/health = ${code}   Web / = ${wcode}"
    break
  fi
  sleep 2
done
if [ "$api_ok" != 1 ]; then
  err "Sync-API antwortet nicht auf 127.0.0.1:${API_PORT}/api/health."
  journalctl -u gardener.service -n 40 --no-pager >&2 2>/dev/null || true
  exit 1
fi
if [ "$web_ok" != 1 ]; then
  err "Web-UI antwortet nicht auf 127.0.0.1:${PORT}/."
  tail -n 20 "${LOG_DIR}/nginx/error.log" >&2 2>/dev/null || true
  exit 1
fi

log "=== Setup abgeschlossen (Web :${PORT}, API :${API_PORT} loopback) ==="
