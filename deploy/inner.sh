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
export NODE_ENV=production

# PATH nur ERGÄNZEN (nie überschreiben) – /usr/local/bin fehlt im pct-exec-PATH.
for _p in /usr/local/sbin /usr/local/bin; do
  case ":${PATH:-}:" in
    *":$_p:"*) ;;
    *) export PATH="${PATH:-}${PATH:+:}$_p" ;;
  esac
done

# ---- apt-Helfer mit hartem Timeout und gezielter Fehlerausgabe -------------
apt_run() {
  local tag="$1"; shift
  log "apt: $tag ..."
  if ! timeout 900 apt-get install -y -qq --no-install-recommends \
      -o DPkg::Lock::Timeout=120 \
      -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 \
      -o Acquire::Retries=3 "$@" >>"$APT_LOG" 2>&1; then
    err "apt-Install ($tag) fehlgeschlagen. Relevante Zeilen:"
    grep -nE "^(E:|Err:|W: Failed|.*Depends:|.*has no installation candidate|.*Unable to|.*not going to be installed)" \
      "$APT_LOG" | tail -n 15 >&2 || true
    tail -n 6 "$APT_LOG" >&2 || true
    return 1
  fi
  return 0
}

# ---- Assets prüfen (vom Host gepusht) -------------------------------------
for _f in gardener.service nginx-gardener.conf nginx-security-headers.conf; do
  [ -f "$ASSET_DIR/$_f" ] || { err "Asset fehlt: $ASSET_DIR/$_f (Host-Push unvollständig)."; exit 1; }
done
log "Deploy-Assets vollständig: $ASSET_DIR"

# ---- Basis-Pakete ---------------------------------------------------------
log "=== Basis-Pakete ==="
timeout 300 apt-get update -qq \
  -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 \
  -o Acquire::Retries=3 >>"$APT_LOG" 2>&1 || warn "apt-get update mit Problemen (weiter)"

apt_run "basis-pakete" \
  ca-certificates curl git nginx nodejs npm \
  python3 make g++ \
  || { err "Basis-Pakete fehlen – Setup nicht möglich."; exit 1; }

# Harte Prüfung statt apt-Exit-Code-Vertrauen
for _bin in curl git nginx node npm python3 make g++; do
  command -v "$_bin" >/dev/null 2>&1 || { err "Essenzielles Binary fehlt: $_bin"; exit 1; }
done
log "Basis-Pakete OK (nginx $(nginx -v 2>&1 | sed 's|.*/||'), node $(node -v))"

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
  timeout 300 apt-get update -qq >>"$APT_LOG" 2>&1 || true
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
log "=== Patch: better-sqlite3 auf ^12.11.1 (Node-20-kompatibel) ==="
node -e '
const fs = require("fs");
const f = "backend/package.json";
const j = JSON.parse(fs.readFileSync(f, "utf8"));
const before = j.dependencies["better-sqlite3"];
j.dependencies["better-sqlite3"] = "^12.11.1";
fs.writeFileSync(f, JSON.stringify(j, null, 2) + "\n");
console.log("better-sqlite3: " + before + " -> ^12.11.1");
' || { err "Patch von backend/package.json fehlgeschlagen."; exit 1; }
# Lockfile passt nicht mehr zum geänderten Paket → neu auflösen.
rm -f "$APP_DIR/backend/package-lock.json"
grep -q '"better-sqlite3": "\^12.11.1"' "$APP_DIR/backend/package.json" \
  || { err "Patch-Verifikation fehlgeschlagen (better-sqlite3 nicht gepatcht)."; exit 1; }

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
cd "$APP_DIR"
export NODE_OPTIONS="${NODE_OPTIONS:-} --max-old-space-size=1536"
if ! timeout 1200 npm ci --no-audit --no-fund >>"$APT_LOG" 2>&1; then
  warn "npm ci fehlgeschlagen – versuche npm install:"
  timeout 1200 npm install --no-audit --no-fund --fetch-timeout=60000 --fetch-retries=3 \
    >>"$APT_LOG" 2>&1 || { err "npm install (Frontend) fehlgeschlagen."; tail -n 20 "$APT_LOG" >&2 || true; exit 1; }
fi
log "npm run build (tsc -b && vite build) ..."
if ! timeout 1200 npm run build >>"$APT_LOG" 2>&1; then
  err "Frontend-Build fehlgeschlagen. Letzte Zeilen:"
  tail -n 25 "$APT_LOG" >&2 || true
  exit 1
fi
[ -f "$APP_DIR/dist/index.html" ] || { err "dist/index.html fehlt nach dem Build."; exit 1; }
[ -d "$APP_DIR/dist/locales" ] || warn "dist/locales fehlt – Sprachdateien (de/en/es/fr) könnten 404 liefern."
du -sh "$APP_DIR/dist" | awk '{print "dist: " $1}'
# Build-Abhängigkeiten werden zur Laufzeit nicht gebraucht (~500 MB gespart).
rm -rf "$APP_DIR/node_modules"

# ---- Backend bauen -------------------------------------------------------
log "=== Backend bauen (Express 5 + SQLite) ==="
cd "$APP_DIR/backend"
if ! timeout 1200 npm install --no-audit --no-fund >>"$APT_LOG" 2>&1; then
  err "npm install (Backend) fehlgeschlagen. Letzte Zeilen:"
  tail -n 25 "$APT_LOG" >&2 || true
  exit 1
fi
# Native Modul-Prüfung VOR dem tsc-Lauf: ein fehlendes prebuild würde sonst
# erst beim Service-Start auffallen (Segfault/Exit 139 ist schwer zu deuten).
node -e 'const D=require("better-sqlite3"); const d=new D(":memory:"); d.exec("create table t(x)"); console.log("better-sqlite3 " + require("better-sqlite3/package.json").version + " OK")' \
  || { err "better-sqlite3 lädt nicht (Native-Build/Prebuild defekt)."; exit 1; }
if ! timeout 600 npx tsc >>"$APT_LOG" 2>&1; then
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
nginx -t >>"$APT_LOG" 2>&1 || { err "nginx -t fehlgeschlagen:"; nginx -t 2>&1 | tail -n 15 >&2 || true; exit 1; }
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
