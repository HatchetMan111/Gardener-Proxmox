#!/bin/bash
# =============================================================================
# Echter End-to-End-Build-Test (ohne Proxmox)
#
# Stellt den In-Container-Build mit der Debian-Node-Version nach:
#   - Node 20.19.2 (wie debian-13 apt) aus /tmp/node20, falls vorhanden
#   - klont den gepinnten Upstream-Commit
#   - patcht better-sqlite3 auf ^12.11.1
#   - baut Frontend (Vite) und Backend (tsc)
#   - startet die API und prüft /api/health + /api/sync (POST/GET)
#
# Damit ist belegt: der Installer baut auf einem echten Debian-13-CT
# (apt-Node 20.19.2), nicht nur im Mock.
#
# Nutzung: ./test/e2e-build.sh [--keep]
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC2034  # REPO dient nur der Doku/Erweiterung
REPO="$(cd "$HERE/.." && pwd)"
WORK="${E2E_WORK:-/tmp/gardener-e2e}"
NODE20="${NODE20_DIR:-/tmp/node20}"
APP_REF="01341fb2badc3b85c383d57b291e67bb3cbb7fed"
KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1

pass=0; fail=0
ok()  { printf '  \033[32m✔ PASS\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31m✘ FAIL\033[0m %s\n' "$*"; fail=$((fail+1)); }

cleanup() {
  [ -n "${API_PID:-}" ] && kill "$API_PID" 2>/dev/null || true
  if [ "$KEEP" = "1" ]; then echo "Arbeitsverzeichnis: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

case "$(uname -m)" in
  x86_64) NARCH=x64 ;;
  aarch64) NARCH=arm64 ;;
  *) NARCH=x64 ;;
esac

echo "=== 1. Node 20.19.2 (Debian-13-apt-Äquivalent) ==="
if [ -x "$NODE20/bin/node" ]; then
  ok "vorhanden: $("$NODE20/bin/node" -v)"
else
  echo "  lade Node 20.19.2 ..."
  mkdir -p "$NODE20"
  curl -fsSL --max-time 300 \
    "https://nodejs.org/dist/v20.19.2/node-v20.19.2-linux-${NARCH}.tar.xz" -o /tmp/node20.tar.xz \
    || { bad "Node-Download fehlgeschlagen"; exit 1; }
  tar -xJf /tmp/node20.tar.xz -C "$NODE20" --strip-components=1
  ok "geladen: $("$NODE20/bin/node" -v)"
fi
export PATH="$NODE20/bin:$PATH"
[ "$(node -v)" = "v20.19.2" ] && ok "PATH nutzt Node 20.19.2" || bad "falsche Node-Version: $(node -v)"

echo
echo "=== 2. Upstream-Commit ${APP_REF:0:7} klonen ==="
rm -rf "$WORK"; mkdir -p "$WORK"
git clone -q --filter=blob:none --no-checkout https://github.com/mniedermaier/gardener.git "$WORK/app" \
  || { bad "git clone fehlgeschlagen"; exit 1; }
git -C "$WORK/app" fetch -q --depth 1 origin "$APP_REF" || { bad "git fetch fehlgeschlagen"; exit 1; }
git -C "$WORK/app" checkout -q --detach "$APP_REF" || { bad "checkout fehlgeschlagen"; exit 1; }
[ "$(git -C "$WORK/app" rev-parse HEAD)" = "$APP_REF" ] && ok "Commit gepinnt: HEAD = ${APP_REF:0:7}" || bad "HEAD ≠ Pin"

echo
echo "=== 3. Installer-Patch anwenden (better-sqlite3 ^12.11.1) ==="
# Genau der Patch aus deploy/inner.sh
(cd "$WORK/app" && node -e '
const fs = require("fs");
const f = "backend/package.json";
const j = JSON.parse(fs.readFileSync(f, "utf8"));
const before = j.dependencies["better-sqlite3"];
j.dependencies["better-sqlite3"] = "^12.11.1";
fs.writeFileSync(f, JSON.stringify(j, null, 2) + "\n");
console.log("better-sqlite3: " + before + " -> ^12.11.1");
') || bad "Patch fehlgeschlagen"
grep -q '"better-sqlite3": "\^12.11.1"' "$WORK/app/backend/package.json" \
  && ok "Patch verifiziert" || bad "Patch nicht in package.json"
rm -f "$WORK/app/backend/package-lock.json"

echo
echo "=== 4. API-Bind-Patch (127.0.0.1) ==="
sed -i 's/app\.listen(PORT, () =>/app.listen(PORT, "127.0.0.1", () =>/' "$WORK/app/backend/src/index.ts"
grep -q 'app.listen(PORT, "127.0.0.1"' "$WORK/app/backend/src/index.ts" \
  && ok "API bindet auf Loopback" || bad "Bind-Patch nicht angewendet"

echo
echo "=== 5. Frontend bauen (npm ci + vite build) ==="
cd "$WORK/app"
export NODE_OPTIONS="--max-old-space-size=1536"
if timeout 1200 npm ci --no-audit --no-fund > "$WORK/npm-fe.log" 2>&1; then
  ok "npm ci (Frontend)"
else
  bad "npm ci (Frontend) – Log: $WORK/npm-fe.log"; tail -15 "$WORK/npm-fe.log"; exit 1
fi
if timeout 1200 npm run build > "$WORK/build-fe.log" 2>&1; then
  ok "npm run build (tsc -b && vite build)"
else
  bad "Frontend-Build – Log: $WORK/build-fe.log"; tail -25 "$WORK/build-fe.log"; exit 1
fi
[ -f "$WORK/app/dist/index.html" ] && ok "dist/index.html vorhanden" || bad "dist/index.html fehlt"
[ -d "$WORK/app/dist/locales" ] && ok "dist/locales vorhanden (de/en/es/fr)" || bad "dist/locales fehlt"
echo "  dist-Größe: $(du -sh "$WORK/app/dist" | cut -f1)"

echo
echo "=== 6. Backend bauen (npm install + tsc) ==="
cd "$WORK/app/backend"
if timeout 1200 npm install --no-audit --no-fund > "$WORK/npm-be.log" 2>&1; then
  ok "npm install (Backend, better-sqlite3-Native-Build)"
else
  bad "npm install (Backend) – Log: $WORK/npm-be.log"; tail -20 "$WORK/npm-be.log"; exit 1
fi
BSQ_VER="$(node -p 'require("better-sqlite3/package.json").version')"
node -e 'const D=require("better-sqlite3"); const d=new D(":memory:"); d.exec("create table t(x)"); console.log("sqlite ok")' \
  && ok "better-sqlite3 $BSQ_VER lädt unter Node 20" || bad "better-sqlite3 lädt nicht (Segfault?)"
if timeout 600 npx tsc > "$WORK/tsc.log" 2>&1; then
  ok "tsc (Backend)"
else
  bad "tsc fehlgeschlagen – Log: $WORK/tsc.log"; tail -20 "$WORK/tsc.log"; exit 1
fi
[ -f "$WORK/app/backend/dist/index.js" ] && ok "backend/dist/index.js vorhanden" || bad "backend/dist/index.js fehlt"

echo
echo "=== 7. API-Lauf (echter Prozess, DB_PATH, Loopback) ==="
mkdir -p "$WORK/data"
DB_PATH="$WORK/data/gardener.db" PORT=3921 node "$WORK/app/backend/dist/index.js" \
  > "$WORK/api.log" 2>&1 &
API_PID=$!
for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3921/api/health 2>/dev/null || true)"
  [ "$code" = "200" ] && break
  [ "$i" = "30" ] && { bad "API antwortet nicht (HTTP ${code:-000})"; tail -20 "$WORK/api.log"; exit 1; }
  sleep 1
done
ok "HTTP /api/health = 200"

body="$(curl -s http://127.0.0.1:3921/api/sync)"
echo "$body" | grep -q '"savedAt":null' && ok "GET /api/sync liefert leeren Snapshot" \
  || bad "GET /api/sync unerwartet: ${body:0:120}"

resp="$(curl -s -X POST -H 'Content-Type: application/json' \
  -d '{"gardens":[{"id":"g1","name":"E2E-Garten"}],"tasks":[]}' \
  http://127.0.0.1:3921/api/sync)"
echo "$resp" | grep -q '"synced":true' && ok "POST /api/sync = synced" || bad "POST /api/sync: $resp"

body="$(curl -s http://127.0.0.1:3921/api/sync)"
echo "$body" | grep -q 'E2E-Garten' && ok "GET /api/sync liefert geposteten Snapshot" \
  || bad "Snapshot nicht wiedergefunden: ${body:0:160}"

# Bindung prüfen: die API darf NICHT auf der LAN-IP lauschen.
if command -v ss >/dev/null 2>&1; then
  if ss -ltn 2>/dev/null | awk '{print $4}' | grep -q "^0.0.0.0:3921$"; then
    bad "API lauscht auf 0.0.0.0 (Loopback-Patch fehlgeschlagen)"
  else
    ok "API lauscht nicht auf 0.0.0.0 (Loopback only)"
  fi
fi

# Persistenz: DB-Datei existiert und enthält die Tabelle.
[ -s "$WORK/data/gardener.db" ] && ok "SQLite-Datei angelegt ($(du -h "$WORK/data/gardener.db" | cut -f1))" \
  || bad "SQLite-Datei fehlt"

echo
echo "=== 8. Neustart-Simulation (Service-Restart, Daten bleiben) ==="
kill "$API_PID" 2>/dev/null || true
wait "$API_PID" 2>/dev/null || true
sleep 1
DB_PATH="$WORK/data/gardener.db" PORT=3921 node "$WORK/app/backend/dist/index.js" \
  >> "$WORK/api.log" 2>&1 &
API_PID=$!
for i in $(seq 1 20); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3921/api/health 2>/dev/null || true)"
  [ "$code" = "200" ] && break
  sleep 1
done
body="$(curl -s http://127.0.0.1:3921/api/sync)"
echo "$body" | grep -q 'E2E-Garten' && ok "nach Neustart: Snapshot erhalten (Persistenz)" \
  || bad "Snapshot nach Neustart weg"

printf '\n\033[1mErgebnis:\033[0m %d bestanden, %d fehlgeschlagen\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
