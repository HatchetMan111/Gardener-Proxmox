#!/bin/bash
# =============================================================================
# Mock-Harness für install/gardener.sh
#
# Führt den Installer in einem User-Namespace (unshare -rm ⇒ EUID 0) mit
# gefälschten Proxmox-Befehlen (pct, pvesm, pveam, pvesh) aus und prüft den
# Ablauf, ohne einen echten Container anzufassen. Auch gefälscht: alles, was
# im Container läuft (apt, systemctl, nginx, node, npm, npx, git, curl …).
#
# Nutzung:
#   ./test/run-harness.sh            # alle Cases
#   ./test/run-harness.sh --keep     # Arbeitsverzeichnis behalten
#   ./test/run-harness.sh -v         # Installer mit bash -x
# =============================================================================

set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
INSTALLER="$REPO/install/gardener.sh"

KEEP=0; VERBOSE=0
for a in "$@"; do
  case "$a" in
    --keep) KEEP=1 ;;
    -v|--verbose) VERBOSE=1 ;;
  esac
done

WORK="$(mktemp -d /tmp/gardener-harness.XXXXXX)"
MOCKBIN="$WORK/bin"
MOCKROOT="$WORK/mockroot"
mkdir -p "$MOCKBIN" "$MOCKROOT/sys/etc" "$MOCKROOT/sys/systemd" "$MOCKROOT/sys/nginx" \
         "$MOCKROOT/sys/log/nginx" "$MOCKROOT/sys/apt" "$MOCKROOT/sys/apt/keyrings" \
         "$MOCKROOT/sys/apt/sources.list.d"
: > "$MOCKROOT/cts"
: > "$WORK/calls.log"
: > "$WORK/installer.log"

CT_DB="$MOCKROOT/cts"
CALLS="$WORK/calls.log"
OUT="$WORK/installer.log"

pass=0; fail=0
green() { printf '  \033[32m✔ PASS\033[0m %s\n' "$*"; }
red()   { printf '  \033[31m✘ FAIL\033[0m %s\n' "$*"; }
title() { printf '\n\033[1m%s\033[0m\n' "$*"; }

check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass=$((pass+1)); green "$d"; else fail=$((fail+1)); red "$d"; fi; }

# Farbcodes entfernen, BEVOR gematcht wird. Sonst zerbricht z. B.
# "Benutzer : \033[0;32mgarten" jedes Muster, das Label und Wert umfasst –
# und das ✔ aus ok() steht selbst mitten im Text (Harness-Grube 17).
strip_ansi() { sed -r 's/\x1B\[[0-9;]*[mK]//g' "$1"; }

check_grep() {
  local d="$1" p="$2" f="${3:-$OUT}" plain
  plain="$(strip_ansi "$f" 2>/dev/null)"
  if printf '%s\n' "$plain" | grep -qF -- "$p"; then
    pass=$((pass+1)); green "$d"
  else fail=$((fail+1)); red "$d (Muster fehlt: $p)"; fi
}
check_not_grep() {
  local d="$1" p="$2" f="${3:-$OUT}" plain
  plain="$(strip_ansi "$f" 2>/dev/null)"
  if printf '%s\n' "$plain" | grep -qF -- "$p"; then
    fail=$((fail+1)); red "$d (unerwünscht: $p)"
  else pass=$((pass+1)); green "$d"; fi
}
check_nogrep() { check_not_grep "$@"; }

cleanup() {
  if [ "$KEEP" = "1" ]; then printf '\nArbeitsverzeichnis: %s\n' "$WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Mocks
# -----------------------------------------------------------------------------
cat > "$MOCKBIN/mocklib.sh" <<'MOCKLIB'
CT_DB="${MOCKROOT}/cts"
: >> "$CT_DB"
ct_exists() { awk -v id="$1" '$1==id{f=1} END{exit !f}' "$CT_DB"; }
ct_status() { awk -v id="$1" '$1==id{print $2}' "$CT_DB"; }
ct_name()   { awk -v id="$1" '$1==id{print $3}' "$CT_DB"; }
ct_set_status() {
  local id="$1" st="$2" tmp="$CT_DB.tmp"
  awk -v id="$id" -v st="$st" '{ if ($1==id) $2=st; print }' "$CT_DB" > "$tmp" && mv "$tmp" "$CT_DB"
}
MOCKLIB

cat > "$MOCKBIN/pct" <<'MOCK'
#!/bin/bash
. "$(dirname "$0")/mocklib.sh"
echo "pct $*" >> "${MOCK_CALLS:-/dev/null}"
cmd="$1"; shift
case "$cmd" in
  list)
    printf 'VMID       Status     Name\n'
    awk '{printf "%-10s %-10s %s\n", $1, $2, $3}' "$CT_DB" ;;
  status)
    ct_exists "$1" || { echo "configuration error: CT $1 does not exist" >&2; exit 1; }
    echo "status: $(ct_status "$1")" ;;
  config)
    ct_exists "$1" || { echo "CT $1 does not exist" >&2; exit 1; }
    printf 'hostname: %s\nonboot: 1\ncores: 2\nmemory: 2048\n' "$(ct_name "$1")" ;;
  create)
    id="$1"; shift
    name="gardener"; rootfs=""
    prev=""
    for a in "$@"; do
      [ "$prev" = "--hostname" ] && name="$a"
      [ "$prev" = "--rootfs" ] && rootfs="$a"
      prev="$a"
    done
    echo "create-rootfs: $rootfs" >> "${MOCK_EXTRA:-/dev/null}"
    echo "create-template: ${1:-?}" >> "${MOCK_EXTRA:-/dev/null}"
    if [ "${FAIL_SPAWN:-0}" = "1" ]; then
      echo "sync_wait: Failed to spawn" >&2
      echo "$id stopped $name" >> "$CT_DB"
      exit 0
    fi
    echo "$id stopped $name" >> "$CT_DB" ;;
  start)
    ct_exists "$1" || exit 1
    if [ "${FAIL_SPAWN:-0}" = "1" ]; then
      # Real: ein CT mit falscher Template-Arch startet ebenfalls nicht.
      echo "Job for CT $1 failed: sync_wait: Failed to spawn" >&2
      exit 1
    fi
    ct_set_status "$1" running ;;
  stop)
    ct_exists "$1" || exit 1
    ct_set_status "$1" stopped ;;
  set) exit 0 ;;
  destroy)
    awk -v id="$1" '$1!=id' "$CT_DB" > "$CT_DB.tmp" && mv "$CT_DB.tmp" "$CT_DB" ;;
  push)
    id="$1"; src="$2"; dst="$3"
    ct_exists "$id" || { echo "CT $id does not exist" >&2; exit 1; }
    mkdir -p "$MOCKROOT/ctroot$id$(dirname "$dst")"
    cp "$src" "$MOCKROOT/ctroot$id$dst"
    echo "push: $dst" >> "${MOCK_EXTRA:-/dev/null}" ;;
  exec)
    id="$1"; shift
    [ "${1:-}" = "--" ] && shift
    ct_exists "$id" || { echo "CT $id does not exist" >&2; exit 255; }
    [ "$(ct_status "$id")" = "running" ] || { echo "CT $id is not running" >&2; exit 255; }

    if printf '%s\n' "$*" | grep -qE "bash -c .*gardener-inner\.sh"; then
      # env-Zuweisungen aus der Argumentliste übernehmen ...
      for a in "$@"; do
        case "$a" in
          [A-Za-z_]*=*) export "$a" ;;
        esac
      done
      # ... und alle Pfade in den simulierten CT-Root umlenken.
      CTROOT="$MOCKROOT/ctroot$id"
      mkdir -p "$CTROOT/root" "$CTROOT/opt" "$CTROOT/var/log" "$CTROOT/etc" \
               "$CTROOT/etc/systemd/system" "$CTROOT/etc/nginx" "$CTROOT/etc/apt/keyrings" \
               "$CTROOT/etc/apt/sources.list.d" "$CTROOT/nginx" "$CTROOT/log/nginx"
      export ASSET_DIR="$CTROOT/root/gardener-assets"
      export APP_DIR="$CTROOT/opt/gardener"
      export SYS_ETC="$CTROOT/etc"
      export SYS_SYSTEMD="$CTROOT/etc/systemd/system"
      export SYS_NGINX="$CTROOT/nginx"
      export SYS_APT="$CTROOT/etc/apt"
      export LOG_DIR="$CTROOT/log"
      export NGINX_LOG_DIR="$CTROOT/nginxlog"
      # Push-Ziel im Mock liegt unter root/gardener-assets → passt zu ASSET_DIR.
      [ "${FAIL_INNER:-0}" = "1" ] && { echo "[FEHLER] simulierter Inner-Fehler"; exit 1; }
      set -o pipefail
      bash "$MOCK_INNER" 2>&1 | tee "$CTROOT/var/log/gardener-inner.log"
      exit "${PIPESTATUS[0]}"
    fi

    case "$*" in
      *"mkdir -p /root/gardener-assets"*) mkdir -p "$MOCKROOT/ctroot$id/root/gardener-assets"; exit 0 ;;
      *"rm -f /root/gardener-inner.sh"*) exit 0 ;;
      *gardener-auth.txt*)
        mkdir -p "$MOCKROOT/ctroot$id/root"
        case "$*" in
          cat*gardener-auth.txt*) cat "$MOCKROOT/ctroot$id/root/gardener-auth.txt" 2>/dev/null || exit 1 ;;
          *"cat >"*)              cat > "$MOCKROOT/ctroot$id/root/gardener-auth.txt" ;;
          *)                      exit 0 ;;
        esac
        exit 0 ;;
      *"hostname -I"*) echo "${MOCK_CT_IP:-10.10.10.50} "; exit 0 ;;
      *"getent hosts"*)
        [ "${DNS_FAIL:-0}" = "1" ] && exit 2
        echo "151.101.2.132 deb.debian.org"; exit 0 ;;
      *"systemctl is-active gardener"*) echo "${MOCK_SVC_STATE:-active}"; exit 0 ;;
      *"systemctl is-active nginx"*) echo active; exit 0 ;;
      *"curl"*"/api/health"*) printf '%s' "${MOCK_API_CODE:-200}"; exit 0 ;;
      *"curl"*) printf '%s' "${MOCK_WEB_CODE:-200}"; exit 0 ;;
      *"cat /etc/resolv.conf"*) echo "nameserver 1.1.1.1"; exit 0 ;;
      *"journalctl"*) echo "(mock journal)"; exit 0 ;;
      *"tail -n"*) echo "(mock log tail)"; exit 0 ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/pct"

cat > "$MOCKBIN/pvesm" <<'MOCK'
#!/bin/bash
echo "pvesm $*" >> "${MOCK_CALLS:-/dev/null}"
[ "$1" = "status" ] || exit 0
[ "${PVESM_EMPTY:-0}" = "1" ] && exit 0
cat <<'TABLE'
Name             Type     Status           Total            Used       Available        %
local             dir      active        96.00 GiB        44.00 GiB        48.00 GiB   45.83%
local-lvm     lvmthin      active       157.00 GiB         1.00 GiB       156.00 GiB    0.64%
backup-nfs         nfs   inactive             0 B              0 B              0 B    0.00%
TABLE
MOCK
chmod +x "$MOCKBIN/pvesm"

cat > "$MOCKBIN/pveam" <<'MOCK'
#!/bin/bash
echo "pveam $*" >> "${MOCK_CALLS:-/dev/null}"
case "$1" in
  list)
    # Cache mit BEIDEN Architekturen – deckt die arm64-Vor-amd64-Grube ab.
    echo "local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst"
    echo "local:vztmpl/debian-12-standard_12.7-1_arm64.tar.zst"
    [ "${TEMPLATE_13:-0}" = "1" ] && echo "local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst"
    ;;
  available)
    echo "debian-12-standard_12.7-1_amd64.tar.zst"
    echo "debian-13-standard_13.1-1_amd64.tar.zst"
    echo "debian-13-standard_13.1-1_arm64.tar.zst" ;;
  update) exit 0 ;;
  download)
    echo "$3" >> "${MOCK_EXTRA:-/dev/null}"
    echo "$3" >> "${MOCKROOT}/downloaded"
    exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/pveam"

cat > "$MOCKBIN/pvesh" <<'MOCK'
#!/bin/bash
echo "pvesh $*" >> "${MOCK_CALLS:-/dev/null}"
[ "$*" = "get /cluster/nextid" ] && { echo "${MOCK_NEXTID:-301}"; exit 0; }
exit 1
MOCK
chmod +x "$MOCKBIN/pvesh"

cat > "$MOCKBIN/apt-get" <<'MOCK'
#!/bin/bash
echo "apt-get $*" >> "${MOCK_CALLS:-/dev/null}"
[ "${FAIL_APT:-0}" = "1" ] && { echo "E: Unable to locate package" >&2; exit 100; }
# NodeSource-Install nachstellen: danach liefert `node -v` v22.
for a in "$@"; do
  if [ "$a" = "nodejs" ] && printf '%s' "$*" | grep -q "install"; then
    echo "22" > "$MOCKROOT/node_major"
  fi
done
exit 0
MOCK
chmod +x "$MOCKBIN/apt-get"

cat > "$MOCKBIN/systemctl" <<'MOCK'
#!/bin/bash
echo "systemctl $*" >> "${MOCK_CALLS:-/dev/null}"
case "$*" in
  "is-active gardener"*) echo "${MOCK_SVC_STATE:-active}"; [ "${MOCK_SVC_STATE:-active}" = active ] ;;
  "is-active nginx"*) echo active ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/systemctl"

cat > "$MOCKBIN/nginx" <<'MOCK'
#!/bin/bash
# nginx -t gibt ZWEI Zeilen aus; das Script prüft auf "syntax is ok".
case "$1" in
  -v) echo "nginx version: nginx/1.26.3"; exit 0 ;;
  -t)
    if [ "${FAIL_NGINX:-0}" = "1" ]; then
      echo "nginx: [emerg] unknown directive \"proxy_pas\" in /etc/nginx/sites-available/gardener.conf:20" >&2
      exit 1
    fi
    echo "nginx: the configuration file /tmp/x.conf syntax is ok"
    echo "nginx: configuration file /tmp/x.conf test is successful"
    exit 0 ;;
esac
exit 0
MOCK
chmod +x "$MOCKBIN/nginx"

cat > "$MOCKBIN/curl" <<'MOCK'
#!/bin/bash
echo "curl $*" >> "${MOCK_CALLS:-/dev/null}"
url=""; out=""; wfmt=0; prev=""
for a in "$@"; do
  case "$a" in http://*|https://*) url="$a" ;; esac
  [ "$a" = '%{http_code}' ] && wfmt=1
  [ "$prev" = "-o" ] && out="$a"
  prev="$a"
done
if [ "$wfmt" = "1" ]; then
  case "$url" in
    *"/api/health"*) printf '%s' "${MOCK_API_CODE:-200}" ;;
    *) printf '%s' "${MOCK_WEB_CODE:-200}" ;;
  esac
  exit 0
fi
if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then
  [ "${FAIL_DOWNLOAD:-0}" = "1" ] && exit 22
  printf 'mock-content\n' > "$out"
fi
exit 0
MOCK
chmod +x "$MOCKBIN/curl"

cat > "$MOCKBIN/node" <<'MOCK'
#!/bin/bash
echo "node $*" >> "${MOCK_CALLS:-/dev/null}"
case "$1" in
  -v)
    if [ -n "${MOCK_NODE_VERSION:-}" ]; then echo "v${MOCK_NODE_VERSION}"; exit 0; fi
    if [ -f "$MOCKROOT/node_major" ]; then
      echo "v$(cat "$MOCKROOT/node_major").23.5"
    else
      echo "v20.19.2"   # Debian-13-apt-Stand
    fi
    exit 0 ;;
  -e)
    # Der native sqlite-Check wird simuliert, alles andere (z. B. das
    # package.json-Patch-Skript) läuft mit dem ECHTEN node.
    if printf '%s' "${2:-}" | grep -qF 'require("better-sqlite3")'; then
      [ "${FAIL_SQLITE:-0}" = "1" ] && { echo "Segmentation fault" >&2; exit 139; }
      [ -f backend/node_modules/better-sqlite3/package.json ] || [ "${MOCK_SQLITE_OK:-0}" = "1" ] || exit 1
      exit 0
    fi
    exec "$REAL_NODE" "$@" ;;
esac
exit 0
MOCK
chmod +x "$MOCKBIN/node"

cat > "$MOCKBIN/npm" <<'MOCK'
#!/bin/bash
echo "npm $*" >> "${MOCK_CALLS:-/dev/null}"
[ "$1" = "-v" ] && { echo "10.8.2"; exit 0; }
[ "${FAIL_NPM:-0}" = "1" ] && { echo "npm ERR! network" >&2; exit 1; }
exit 0
MOCK
chmod +x "$MOCKBIN/npm"

cat > "$MOCKBIN/npx" <<'MOCK'
#!/bin/bash
echo "npx $*" >> "${MOCK_CALLS:-/dev/null}"
[ "${FAIL_TSC:-0}" = "1" ] && { echo "error TS2322: Type mismatch" >&2; exit 2; }
exit 0
MOCK
chmod +x "$MOCKBIN/npx"

cat > "$MOCKBIN/git" <<'MOCK'
#!/bin/bash
echo "git $*" >> "${MOCK_CALLS:-/dev/null}"
case "$*" in
  *"rev-parse HEAD"*) echo "${APP_REF:-01341fb2badc3b85c383d57b291e67bb3cbb7fed}"; exit 0 ;;
esac
if [ "$1" = "clone" ]; then
  for a in "$@"; do last="$a"; done
  mkdir -p "$last"; cp -a "${MOCK_APP_SRC:-}"/* "$last"/ 2>/dev/null || true
  mkdir -p "$last/.git"
  exit 0
fi
exit 0
MOCK
chmod +x "$MOCKBIN/git"

cat > "$MOCKBIN/dpkg-query" <<'MOCK'
#!/bin/bash
# Liefert "ii " für Pakete, sofern FAIL_DPKG_STATE nicht gesetzt ist.
echo "dpkg-query $*" >> "${MOCK_CALLS:-/dev/null}"
if [ "${FAIL_DPKG_STATE:-0}" = "1" ]; then echo "iF "; else echo "ii "; fi
exit 0
MOCK
chmod +x "$MOCKBIN/dpkg-query"

cat > "$MOCKBIN/dpkg" <<'MOCK'
#!/bin/bash
echo "dpkg $*" >> "${MOCK_CALLS:-/dev/null}"
# --print-architecture muss ECHT antworten (host_arch hängt daran);
# --configure/-statoverride sind im Harness folgenlos.
case "$1" in
  --print-architecture) [ -n "${MOCK_ARCH:-}" ] && echo "$MOCK_ARCH" || /usr/bin/dpkg --print-architecture ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/dpkg"

cat > "$MOCKBIN/openssl" <<'MOCK'
#!/bin/bash
echo "Passw0rtHarness42"
MOCK
chmod +x "$MOCKBIN/openssl"

# useradd/id: in der User-Namespace ist /etc/passwd nicht sperrbar.
cat > "$MOCKBIN/useradd" <<'MOCK'
#!/bin/bash
echo "useradd $*" >> "${MOCK_CALLS:-/dev/null}"
exit 0
MOCK
chmod +x "$MOCKBIN/useradd"

cat > "$MOCKBIN/id" <<'MOCK'
#!/bin/bash
# id <user> / id -u
case "$1" in
  -u) [ "$#" = "1" ] && { id -u 2>/dev/null || echo 1000; exit 0; } ;;
esac
if [ "${RUN_USER_EXISTS:-0}" = "1" ]; then exit 0; fi
echo "id: '$1': no such user" >&2
exit 1
MOCK
chmod +x "$MOCKBIN/id"

cat > "$MOCKBIN/htpasswd" <<'MOCK'
#!/bin/bash
echo "htpasswd $*" >> "${MOCK_CALLS:-/dev/null}"
# -bc <file> <user> <pass>
[ "$1" = "-bc" ] || exit 1
printf '%s:$apr1$mock$hash\n' "$3" > "$2"
exit 0
MOCK
chmod +x "$MOCKBIN/htpasswd"

cat > "$MOCKBIN/chown" <<'MOCK'
#!/bin/bash
exit 0
MOCK
chmod +x "$MOCKBIN/chown"

# python3 muss ECHT laufen (das Auth-Injektionsskript schreibt die nginx-Conf).
cat > "$MOCKBIN/python3" <<'MOCK'
#!/bin/bash
exec "${REAL_PYTHON:-/usr/bin/python3}" "$@"
MOCK
chmod +x "$MOCKBIN/python3"

for b in make g++; do
  printf '#!/bin/bash\nexit 0\n' > "$MOCKBIN/$b"
  chmod +x "$MOCKBIN/$b"
done

# -----------------------------------------------------------------------------
# Fixtures
# -----------------------------------------------------------------------------
mkdir -p "$MOCKROOT/appsrc/backend/src"
cat > "$MOCKROOT/appsrc/backend/package.json" <<'JSON'
{
  "name": "gardener-backend",
  "private": true,
  "version": "1.0.0",
  "type": "module",
  "dependencies": {
    "better-sqlite3": "^13.0.3",
    "cors": "^2.8.5",
    "express": "^5.1.0"
  }
}
JSON
cat > "$MOCKROOT/appsrc/backend/src/index.ts" <<'TS'
const app = express();
app.listen(PORT, () => { console.log("up"); });
TS
touch "$MOCKROOT/appsrc/package.json"

# Inner-Kopie, in der die Install-Schritte (npm-Build) nicht wirklich laufen:
# Statt die App zu bauen, legt der Mock die erwarteten Artefakte an.
cp "$REPO/deploy/inner.sh" "$MOCKROOT/inner-real.sh"

# -----------------------------------------------------------------------------
# Runner
# -----------------------------------------------------------------------------
reset_state() {
  rm -rf "$MOCKROOT/ctroot"* "$MOCKROOT/downloaded" "$MOCKROOT/node_major" 2>/dev/null || true
  : > "$CT_DB"; : > "$CALLS"; : > "$OUT"; : > "$WORK/extra.log"
  unset FAIL_SPAWN FAIL_INNER FAIL_APT FAIL_NPM FAIL_TSC FAIL_SQLITE FAIL_NGINX \
        FAIL_DOWNLOAD DNS_FAIL MOCK_SVC_STATE MOCK_API_CODE MOCK_WEB_CODE \
        MOCK_NEXTID MOCK_CT_IP MOCK_NODE_VERSION TEMPLATE_13 PVESM_EMPTY \
        AUTH_ENABLE AUTH_USER AUTH_PASS MOCK_SQLITE_OK 2>/dev/null || true
}

CASE_NO=0
snapshot() { :; }

run_installer() {
  CASE_NO=$((CASE_NO+1))
  snapshot
  # Wrapper erzeugen (Variablen müssen beim Schreiben expandiert werden).
  local wrapper="$WORK/run-one.sh" lever_lines=""
  local _v _val
  for _v in FAIL_SPAWN FAIL_INNER FAIL_APT FAIL_NPM FAIL_TSC FAIL_SQLITE FAIL_NGINX \
            FAIL_DOWNLOAD DNS_FAIL MOCK_SVC_STATE MOCK_API_CODE MOCK_WEB_CODE \
            MOCK_NEXTID MOCK_CT_IP MOCK_NODE_VERSION TEMPLATE_13 PVESM_EMPTY \
            AUTH_ENABLE AUTH_USER AUTH_PASS; do
    _val="${!_v:-}"
    [ -n "$_val" ] && lever_lines+="export ${_v}='${_val}'"$'\n'
  done
  cat > "$wrapper" <<WRAPPER
#!/bin/bash
set -Eeuo pipefail
export PATH="$MOCKBIN:\$PATH"
export MOCKROOT="$MOCKROOT" MOCK_CALLS="$CALLS"
export MOCK_EXTRA="$WORK/extra.log"
export MOCK_APP_SRC="$MOCKROOT/appsrc"
export MOCK_INNER="$MOCKROOT/inner-real.sh"
export APP_REF="01341fb2badc3b85c383d57b291e67bb3cbb7fed"
export VERBOSE="$VERBOSE"
export REAL_NODE="$(command -v node)"
export REAL_PYTHON="$(command -v python3)"
# Fail-Lever und Zustands-Schalter an die Mock-Prozesse durchreichen.
$lever_lines
cd "$MOCKROOT"
if [ "\${VERBOSE:-0}" = "1" ]; then
  bash -x "$INSTALLER" "\$@"
else
  bash "$INSTALLER" "\$@"
fi
WRAPPER
  chmod +x "$wrapper"
  set +e
  unshare -rm "$wrapper" "$@" > "$OUT" 2>&1
  local rc=$?
  set -e
  echo "$rc" > "$WORK/rc"
  if [ "$KEEP" = "1" ]; then cp "$OUT" "$WORK/case-$CASE_NO.log" 2>/dev/null || true; fi
  return 0
}
rc_of() { cat "$WORK/rc" 2>/dev/null || echo 99; }

# Der Inner läuft im Mock-Root: Pfade umlenken und Build-Schritte durch
# Artefakt-Erzeugung ersetzen (der echte Build wird separat geprüft).
render_inner_mock() {
  python3 - <<'PY'
import os
src = open(os.environ["REPO"] + "/deploy/inner.sh").read()
# Pfade kommen per env aus dem pct-Mock; Defaults bleiben produktiv.

# Build-Schritte ersetzen: keine echten npm/git-Läufe im Harness.
import re
# 1. git-Block: Quelle aus Fixture kopieren
start = src.index('log "=== App-Code')
end = src.index('# ---- Upstream-Kompatibilitätspatches')
src = src[:start] + '''log "=== App-Code (Harness-Fixture) ==="
mkdir -p "$APP_DIR"
cp -a "$MOCK_APP_SRC"/. "$APP_DIR"/
mkdir -p "$APP_DIR/.git"
HEAD_SHA="$APP_REF"
log "App bei $HEAD_SHA"

''' + src[end:]

# 2. Frontend-Build: dist/index.html + locales erzeugen
start = src.index('log "=== Frontend bauen')
end = src.index('# ---- Backend bauen')
src = src[:start] + '''log "=== Frontend bauen (Harness: Artefakte) ==="
cd "$APP_DIR"
[ "${FAIL_NPM:-0}" = "1" ] && { echo "npm ERR! network" >&2; exit 1; }
mkdir -p "$APP_DIR/dist/assets" "$APP_DIR/dist/locales/de"
printf '<!doctype html><div id=root></div>' > "$APP_DIR/dist/index.html"
printf '{}' > "$APP_DIR/dist/locales/de/translation.json"
log "dist: harness"

''' + src[end:]

# 3. Backend-Build: dist/index.js + node_modules-Marker erzeugen
start = src.index('log "=== Backend bauen')
end = src.index('# ---- Rechte + Datenverzeichnis')
src = src[:start] + '''log "=== Backend bauen (Harness: Artefakte) ==="
cd "$APP_DIR/backend"
[ "${FAIL_SQLITE:-0}" = "1" ] && { echo "better-sqlite3 laedt nicht" >&2; exit 1; }
mkdir -p "$APP_DIR/backend/dist" "$APP_DIR/backend/node_modules/better-sqlite3"
printf '{}' > "$APP_DIR/backend/node_modules/better-sqlite3/package.json"
printf 'console.log("api")' > "$APP_DIR/backend/dist/index.js"
[ -f "$APP_DIR/backend/dist/index.js" ] || { echo "backend/dist/index.js fehlt." >&2; exit 1; }
log "Backend gebaut (Harness)."

''' + src[end:]

os.makedirs(os.environ["MOCKROOT"], exist_ok=True)
open(os.environ["MOCKROOT"] + "/inner-real.sh", "w").write(src)
print("inner-mock gerendert")
PY
}

# -----------------------------------------------------------------------------
printf '\033[1mGardener-Proxmox Harness\033[0m  (%s)\n' "$(date '+%H:%M:%S')"
export REPO MOCKROOT
render_inner_mock >/dev/null

title "Case 1: Neu-Installation (Happy Path, --yes)"
reset_state
export MOCK_NEXTID=301
run_installer --yes
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Thin-Pool automatisch gewählt" "local-lvm (LVM-Thin-Pool"
check_grep "amd64-Template gewählt (nicht arm64)" "debian-12-standard_12.7-1_amd64.tar.zst"
check_nogrep "kein arm64-Rootfs" "arm64.tar.zst"
check_grep "CT erstellt" "Erstelle Container 301"
check_grep "IP ermittelt" "CT-IP: 10.10.10.50"
check_grep "Service active" "systemctl is-active gardener: active"
check_grep "Web 200" "HTTP / = 200 (Web-UI)"
check_grep "API 200" "HTTP /api/health = 200 (Sync-API)"
check_grep "API via nginx 200" "HTTP /api/health via nginx = 200"
check_grep "URL in Summary" "http://10.10.10.50:8080"
check "rootfs auf Thin-Pool" grep -qF "create-rootfs: local-lvm:8" "$WORK/extra.log"
check "Template aus local:vztmpl" grep -qF "create-template: local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst" "$WORK/extra.log"
check "nginx-Conf installiert" test -f "$MOCKROOT/ctroot301/nginx/sites-available/gardener.conf"
check "systemd-Unit installiert" test -f "$MOCKROOT/ctroot301/etc/systemd/system/gardener.service"
check "env-Datei installiert" test -f "$MOCKROOT/ctroot301/etc/gardener.env"
check "dist gebaut + lesbar" bash -c "[ -r '$MOCKROOT/ctroot301/opt/gardener/dist/index.html' ]"

title "Case 2: Update auf bestehendem CT"
reset_state
run_installer --yes
run_installer --update
check "Update Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Update-Modus" "Update auf CT 301"

title "Case 3: Status"
reset_state
run_installer --yes
run_installer --status
check "Status Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Status-URL" "Web-UI: http://10.10.10.50:8080"
check_grep "Status HTTP" "HTTP /: 200"

title "Case 4: Uninstall"
reset_state
run_installer --yes --id 303
run_installer --uninstall --id 303 --yes
check "Uninstall Exit-Code 0" test "$(rc_of)" = "0"
check "CT 303 entfernt" bash -c "! awk '\$1==303{f=1} END{exit !f}' '$CT_DB'"

title "Case 5: Spawn scheitert (arm64-Template-Grube)"
reset_state
export FAIL_SPAWN=1
run_installer --yes
check "bricht ab" test "$(rc_of)" != "0"
check_grep "Architektur-Diagnose" "Template-Architektur"
check_grep "Reinstall-Hinweis" "pct destroy"

title "Case 6: DNS tot"
reset_state
export DNS_FAIL=1
run_installer --yes
check "bricht ab" test "$(rc_of)" != "0"
check_grep "DNS-Fallback versucht" "Fallback-Nameserver"
check_grep "DNS-Diagnose" "getent hosts"

title "Case 7: nginx -t scheitert"
reset_state
export FAIL_NGINX=1
run_installer --yes
check "bricht ab" test "$(rc_of)" != "0"
check_grep "nginx-Fehler im Inner-Log" "nginx-Config ungültig"

title "Case 8: better-sqlite3 lädt nicht"
reset_state
export FAIL_SQLITE=1
run_installer --yes
check "bricht ab" test "$(rc_of)" != "0"
check_grep "klare Diagnose" "better-sqlite3"

title "Case 9: npm-Build scheitert"
reset_state
export FAIL_NPM=1
run_installer --yes
check "bricht ab" test "$(rc_of)" != "0"
check_grep "Build-Diagnose" "npm ERR"

title "Case 10: Basic-Auth"
reset_state
run_installer --yes --auth --auth-user garten --auth-pass geheim123
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Auth-Benutzer" "Benutzer : garten"
check_grep "Auth-Passwort" "Passwort : geheim123"
check_grep "htpasswd im Inner" "Basic-Auth aktiv (Benutzer: garten)" "$MOCKROOT/ctroot301/var/log/gardener-inner.log" "$MOCKROOT/ctroot301/var/log/gardener-inner.log"
check "auth_basic in nginx-Conf" grep -q "auth_basic_user_file" "$MOCKROOT/ctroot301/nginx/sites-available/gardener.conf"
check "Auth im CT persistiert" grep -q "AUTH_ENABLE=1" "$MOCKROOT/ctroot301/root/gardener-auth.txt"

title "Case 11: kein Storage aktiv"
reset_state
export PVESM_EMPTY=1
run_installer --yes
check "läuft weiter" test "$(rc_of)" = "0"
check_grep "Fallback-Warnung" "Kein aktiver Container-Storage"

title "Case 12: unbekannte Option"
reset_state
run_installer --quatsch
check "bricht ab" test "$(rc_of)" != "0"
check_grep "Hinweis auf --help" "Unbekannte Option: --quatsch"

title "Case 13: Einzeiler-Form mit -- --update"
reset_state
run_installer --yes
w13="$WORK/run-oneliner.sh"
cat > "$w13" <<WRAP13
#!/bin/bash
export PATH="$MOCKBIN:\$PATH"
export MOCKROOT="$MOCKROOT" MOCK_CALLS="$CALLS"
export MOCK_EXTRA="$WORK/extra.log"
export MOCK_APP_SRC="$MOCKROOT/appsrc"
export MOCK_INNER="$MOCKROOT/inner-real.sh"
export APP_REF="01341fb2badc3b85c383d57b291e67bb3cbb7fed"
export REAL_NODE="$(command -v node)"
export GARDENER_REPO_DIR="$REPO"
cd "$MOCKROOT"
# Echte Einzeiler-Form: $0 bekommt "--", die Option landet in \$@
bash -c "\$(cat "$INSTALLER")" -- --update
WRAP13
chmod +x "$w13"
set +e
unshare -rm "$w13" > "$OUT" 2>&1
rc=$?
set -e
check "Einzeiler-Form Exit 0" test "$rc" = "0"
check_grep "Update lief" "Update auf CT 301"

title "Case 14: --update bei gestopptem CT (ensure_ct_running)"
reset_state
run_installer --yes
awk '{ if ($1==301) $2="stopped"; print }' "$CT_DB" > "$CT_DB.tmp" && mv "$CT_DB.tmp" "$CT_DB"
run_installer --update
check "Update startet CT selbst" test "$(rc_of)" = "0"
check_grep "CT wurde gestartet" "CT 301 ist gestoppt – starte ihn"

title "Case 15: Debian-13-Template bevorzugt"
reset_state
export TEMPLATE_13=1
run_installer --yes
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Debian-13 gewählt" "debian-13-standard_13.1-1_amd64.tar.zst"

# -----------------------------------------------------------------------------
# Statische Vertrags-Prüfungen gegen das ECHTE deploy/inner.sh.
# Der Harness ersetzt die Build-Blöcke durch Artefakte und kann diese Fehler
# daher nicht dynamisch fangen – jede Zeile hier steht für einen Live-Bug im
# echten Debian-13-CT (2026-12-07).
# -----------------------------------------------------------------------------
INNER="$REPO/deploy/inner.sh"

title "Case 16: kein globales NODE_ENV=production vor dem Build"
# Live-Bug: NODE_ENV=production ließ npm alle devDependencies auslassen
# (373 statt 554 Pakete) → `tsc -b` kannte vite/typescript/vitest nicht.
check_not_grep_static() { local d="$1" p="$2"; if grep -qF -- "$p" "$INNER"; then fail=$((fail+1)); red "$d"; else pass=$((pass+1)); green "$d"; fi; }
check_grep_static() { local d="$1" p="$2"; if grep -qF -- "$p" "$INNER"; then pass=$((pass+1)); green "$d"; else fail=$((fail+1)); red "$d (fehlt: $p)"; fi; }

check_not_grep_static "kein export NODE_ENV=production" "export NODE_ENV=production"
check_grep_static "Frontend nutzt --include=dev" "npm ci --include=dev"
check_grep_static "Frontend-Build setzt NODE_ENV=development" "NODE_ENV=development"

title "Case 17: better-sqlite3-Prebuild statt node-gyp"
# Live-Bug: npm ruft trotz gypfile:false `node-gyp rebuild` auf → braucht
# Compiler, scheitert an fchown/EINVAL. --ignore-scripts nutzt den Prebuild.
check_grep_static "Backend nutzt --ignore-scripts" "npm install --ignore-scripts"

title "Case 18: nginx-postinst abgesichert"
# Live-Bug: nginx-common postinst chownt /var/log/nginx + access/error.log;
# scheitert das, bleibt dpkg "iF" und jeder weitere apt-Lauf bricht ab.
check_grep_static "Log-Verzeichnis wird vorab angelegt" 'local dir="/var/log/nginx"'
check_grep_static "statoverride für das Verzeichnis" 'dpkg-statoverride --add root adm 0755 "$dir"'
check_grep_static "statoverride für access.log" 'dpkg-statoverride --add www-data adm 0640 "$dir/access.log"'

title "Case 19: apt-Diagnose zeigt dpkg-Fehler"
# Live-Bug: der alte Filter kannte nur "E:"/"Depends:"; dpkg-Fehler fielen
# durch und der Nutzer sah nur Trigger-Zeilen (man-db, ca-certificates).
check_grep_static "Fehlerblock-Funktion vorhanden" "show_apt_failure()"
check_grep_static "Filter kennt dpkg: error" "dpkg: error"
check_grep_static "Filter kennt chown:" "chown: "
check_grep_static "Filter kennt subprocess returned error" "subprocess returned error"

title "Case 20: Node 22 (Prebuild-Träger) statt Debian-Node 20"
# Node 20 (ABI 115) hat KEIN better-sqlite3-Prebuild → Quellcode-Build nötig.
check_grep_static "NodeSource node_22.x wird genutzt" "nodesource.com/node_22.x"
check_grep_static "Prebuild-Begründung dokumentiert" "ABI 127"

title "Case 21: PATH enthält /usr/sbin (nginx)"
# Live-Bug: nginx liegt in /usr/sbin; fehlte im PATH → `command -v nginx`
# falsch-negativ, Installer brach nach erfolgreicher Installation ab.
check_grep_static "PATH ergänzt /usr/sbin" "/usr/sbin"

title "Case 22: gnupg-Check auf gpg (Meta-Paket)"
check_grep_static "Prüfung nutzt gpg" "for _bin in curl git nginx gpg;"

title "Case 23: apt-Exit != 0 ist kein Fehler, wenn Pakete konfiguriert sind"
# Live-Bug (CT 123 ProxSmartHome): apt lieferte Exit 100, Log zeigte
# "Setting up nodejs" + Trigger + NULL Fehlerzeilen → Installer brach ab,
# obwohl nodejs "ii" und lauffähig war. Ursache ist ein Hook/Trigger-Exit.
# Reproduziert mit 'DPkg::Post-Invoke { "exit 1"; }': Exit 100, Status ii.
check_grep_static "Paketzustand wird geprüft" "apt_pkgs_installed()"
check_grep_static "nur ii zählt als konfiguriert" '[ "${st:0:2}" = "ii" ]'
check_grep_static "dpkg --configure -a vor der Bewertung" "dpkg --configure -a"
check_grep_static "NodeSource prüft node -v statt apt-Exit" "if ! node22_ok; then"
# Ohne force-confdef/confold fragt dpkg im pct-exec (kein TTY) interaktiv und hängt stumm.
check_grep_static "dpkg-Prompts unterdrückt (confdef)" "DPkg::Options::=--force-confdef"
check_grep_static "dpkg-Prompts unterdrückt (confold)" "DPkg::Options::=--force-confold"

printf '\n\033[1mErgebnis:\033[0m %d bestanden, %d fehlgeschlagen\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
