#!/usr/bin/env bash
# NexPanel installer and updater: Ubuntu 22.04 / 24.04, x86_64.
#
#   curl -fsSL https://raw.githubusercontent.com/Mightyjay396/nexpanel/main/install.sh | sudo bash
#   curl -fsSL https://raw.githubusercontent.com/Mightyjay396/nexpanel/main/install.sh | sudo bash -s -- --http-port 8080
#
# Options:
#   --http-port N      HTTP port for viewers, apps and the panel (default 80; if it is already used, the first free one from 25461)
#   --https-port N     HTTPS port, used once an SSL certificate is installed (default 443; if used, the first free one from 25463)
#   --admin-user NAME  first administrator (default admin; a random password is printed at the end)
#   --version vX.Y.Z   release to install (default: latest)
#   --file PATH        install from a downloaded nexpanel-linux-amd64.tar.gz instead of GitHub
#   --update           update an existing installation (automatic when one is found)
#   --no-backup-reader skip the private MariaDB used to import XC_VM / XUI backup files
#   -y, --yes          do not ask for confirmation
# Ports can be changed later in the panel: Servers > Edit server.
# Updates: Updates page in the panel (one click, load balancers one by one), or run this installer again.
set -euo pipefail

REPO="${NEXPANEL_REPO:-Mightyjay396/nexpanel}"
HTTP_PORT=80
HTTPS_PORT=443
ADMIN_USER="admin"
VERSION=latest
FILE=""
MODE=install
BACKUP_READER=1
YES=0
ENV_FILE=/etc/nexpanel/nexpanel.env
ROOT=/opt/nexpanel

STEP="starting"
say() { STEP="$*"; printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWarning:\033[0m %s\n' "$*" >&2; }
die() { DIED=1; printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }
# never a silent stop: the installer says where it stopped and what to do
T=""
trap 'rc=$?; [ -n "${DIED:-}" ] || { DIED=1; UNEXPECTED=1; printf "\033[1;31mError:\033[0m the installer stopped during \"%s\" (line %s, exit %s): %s\n" "$STEP" "$LINENO" "$rc" "$BASH_COMMAND" >&2; }' ERR
np_exit() {
  local rc=$?
  [ -n "$T" ] && rm -rf "$T"
  [ "$rc" != 0 ] || return 0
  if [ -z "${DIED:-}" ]; then
    UNEXPECTED=1
    printf '\033[1;31mError:\033[0m the installer stopped during "%s" (exit %s).\n' "$STEP" "$rc" >&2
  fi
  [ -z "${UNEXPECTED:-}" ] || printf 'Run the installer again: it continues where it stopped and keeps what is done. If it stops at the same place,\nsend the lines above to NexPanel support.\n' >&2
}
trap np_exit EXIT
# seamless engine switch: the running engine (its MainPID wrote the marker) hands its viewers to the new binary
np_can_handover() { local mp; mp=$(systemctl show -p MainPID --value "$1"); [ -n "$mp" ] && [ "$mp" != 0 ] && [ "$(cat "/run/$1/handover.pid" 2>/dev/null)" = "$mp" ]; }
np_handover() {
  local u=$1 old new i
  old=$(systemctl show -p MainPID --value "$u")
  systemctl reload "$u" || return 1
  for i in $(seq 1 90); do
    sleep 1
    new=$(systemctl show -p MainPID --value "$u")
    if [ "$new" != "$old" ] && [ "$new" != 0 ] && [ "$(cat "/run/$u/handover.pid" 2>/dev/null)" = "$new" ]; then
      sleep 5
      [ "$(systemctl show -p MainPID --value "$u")" = "$new" ] && systemctl is-active -q "$u"
      return
    fi
  done
  return 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --http-port) HTTP_PORT="${2:-}"; shift 2 ;;
    --https-port) HTTPS_PORT="${2:-}"; shift 2 ;;
    --admin-user) ADMIN_USER="${2:-}"; shift 2 ;;
    --version) VERSION="${2:-}"; shift 2 ;;
    --file) FILE="${2:-}"; shift 2 ;;
    --update) MODE=update; shift ;;
    --no-backup-reader) BACKUP_READER=0; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) sed -n '2,19p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

# ---- checks ----
[ "$(id -u)" = 0 ] || die "run the installer as root (sudo)"
[ "$(uname -m)" = x86_64 ] || die "NexPanel needs an x86_64 server (found $(uname -m))"
command -v systemctl >/dev/null || die "systemd is required"
# read in a subshell: /etc/os-release defines VERSION, which would replace --version
os() { (. /etc/os-release && eval "echo \"\${$1:-}\""); }
case "$(os ID):$(os VERSION_ID)" in
  ubuntu:22.04|ubuntu:24.04) ;;
  *) die "Ubuntu 22.04 or 24.04 is required (found $(os PRETTY_NAME))" ;;
esac
if [ "$MODE" = install ] && [ -f "$ENV_FILE" ]; then
  say "NexPanel is already installed on this server: updating it (your ports, data and passwords are kept)"
  MODE=update
fi

port_ok() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
port_busy() { ss -Hltn "sport = :$1" 2>/dev/null | grep -q .; }
# free for NexPanel: not listened on, not one of its own internal ports, not the other port chosen ($2)
port_free() { ! port_busy "$1" && [ "$1" != "${2:-}" ] && case "$1" in 5432|6390|25500|25501|25599) false ;; *) true ;; esac; }
# the wanted port, or when it is taken the first free one from $2 up (changed later in Servers > Edit server)
pick_port() {
  local p=$1
  port_free "$p" "${3:-}" && { echo "$p"; return; }
  p=$2
  until port_free "$p" "${3:-}"; do p=$((p + 1)); [ "$p" -le 65535 ] || die "no free port found for NexPanel"; done
  echo "$p"
}
if [ "$MODE" = install ]; then
  [[ "$ADMIN_USER" =~ ^[A-Za-z0-9_.-]{3,32}$ ]] || die "--admin-user: 3 to 32 letters, digits, . _ -"
  for p in "$HTTP_PORT" "$HTTPS_PORT"; do port_ok "$p" || die "invalid port: $p"; done
  WANT_HTTP=$HTTP_PORT WANT_HTTPS=$HTTPS_PORT
  HTTP_PORT=$(pick_port "$WANT_HTTP" 25461)
  HTTPS_PORT=$(pick_port "$WANT_HTTPS" 25463 "$HTTP_PORT")
  port_ok "$HTTP_PORT" && port_ok "$HTTPS_PORT" || die "no free port found for NexPanel"
  [ "$HTTP_PORT" = "$WANT_HTTP" ] || warn "port $WANT_HTTP is already used on this server (XC_VM, nginx, apache...): NexPanel uses port $HTTP_PORT for HTTP instead (change it later in Servers > Edit server)"
  [ "$HTTPS_PORT" = "$WANT_HTTPS" ] || warn "port $WANT_HTTPS is already used on this server: NexPanel uses port $HTTPS_PORT for HTTPS instead (change it later in Servers > Edit server)"
  if [ "$YES" = 0 ] && [ -t 0 ]; then
    printf 'Install NexPanel (HTTP port %s, HTTPS port %s, admin "%s")? [Y/n] ' "$HTTP_PORT" "$HTTPS_PORT" "$ADMIN_USER"
    read -r a; case "$a" in n|N|no|NO) DIED=1; exit 1 ;; esac
  fi
fi

T=$(mktemp -d)

# ---- downloads ----
# GitHub serves NexPanel only over HTTPS (http:// is redirected to https://), so there is no plain HTTP way to it, and
# none would be safe: whoever sits between the server and GitHub could change what runs here as root. When a server
# refuses HTTPS, the usual causes are fixed once (its clock, its trusted certificates), then the download is retried.
# Plain HTTP is only used where what comes is checked anyway: the signed PostgreSQL packages, the public IP shown.
TLS_FIXED=0
tls_fix() {
  [ "$TLS_FIXED" = 0 ] || return 1
  TLS_FIXED=1
  warn "this server refuses HTTPS ($1): checking its clock and its trusted certificates"
  local d web off
  d=$(curl -sI --max-time 10 http://archive.ubuntu.com/ 2>/dev/null | tr -d '\r' | sed -n 's/^[Dd]ate: //p' | head -1 || true)
  if [ -n "$d" ] && web=$(date -d "$d" +%s 2>/dev/null); then
    off=$(( $(date +%s) - web )); off=${off#-}
    if [ "$off" -gt 300 ]; then
      warn "the server clock is wrong by $off s (it says $(date -u '+%F %T') UTC, the internet $d): setting it"
      timedatectl set-ntp true >/dev/null 2>&1 || true
      date -s "$d" >/dev/null 2>&1 || warn "the clock could not be set here: set it (timedatectl / your provider's panel), then run the installer again"
    fi
  fi
  # Ubuntu's own mirrors answer over HTTP (their packages are signed): the certificates can always be put back
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq --reinstall ca-certificates >/dev/null 2>&1 || true
  update-ca-certificates >/dev/null 2>&1 || true
}
# fetch URL FILE: over HTTPS; once more after tls_fix when it is HTTPS itself that failed (handshake, certificate)
fetch() {
  local rc=0 err
  err=$(curl -fsSL --retry 3 -o "$2" "$1" 2>&1) || rc=$?
  [ "$rc" != 0 ] || return 0
  case "$rc" in
    35|51|53|54|58|59|60|64|66|77|80|82|83|90|91)
      if tls_fix "curl error $rc"; then
        err=$(curl -fsSL --retry 3 -o "$2" "$1" 2>&1) && return 0
      fi ;;
  esac
  printf '%s\n' "$err" >&2
  return 1
}
offline_hint() {
  printf 'Without HTTPS to GitHub from this server: on another computer download nexpanel-linux-amd64.tar.gz and install.sh\nfrom https://github.com/%s/releases, copy both here, then run: sudo bash install.sh --file nexpanel-linux-amd64.tar.gz\n' "$REPO" >&2
}

# ---- release ----
if [ -n "$FILE" ]; then
  [ -f "$FILE" ] || die "file not found: $FILE"
  cp "$FILE" "$T/nexpanel.tar.gz"
else
  command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null; }
  if [ "$VERSION" = latest ]; then BASE="https://github.com/$REPO/releases/latest/download"; else BASE="https://github.com/$REPO/releases/download/$VERSION"; fi
  say "Downloading NexPanel ($VERSION)"
  fetch "$BASE/nexpanel-linux-amd64.tar.gz" "$T/nexpanel.tar.gz" || { offline_hint; die "download failed: $BASE/nexpanel-linux-amd64.tar.gz"; }
  if fetch "$BASE/SHA256SUMS" "$T/SHA256SUMS" 2>/dev/null; then
    (cd "$T" && sed 's/nexpanel-linux-amd64.tar.gz/nexpanel.tar.gz/' SHA256SUMS | sha256sum -c --quiet -) || die "checksum mismatch, download again"
  fi
fi
tar xzf "$T/nexpanel.tar.gz" -C "$T"
R="$T/nexpanel"
[ -x "$R/bin/nexstream" ] && [ -d "$R/panel" ] || die "this archive is not a NexPanel release"
NEW_VERSION=$(cat "$R/VERSION" 2>/dev/null || echo "?")

# ---- system packages ----
say "Checking system packages (PostgreSQL 17, certbot)"
export DEBIAN_FRONTEND=noninteractive
# only missing packages are installed: nothing already on the server is upgraded or restarted
PKGS=""
for p in curl ca-certificates gnupg sudo openssl iproute2 certbot logrotate; do dpkg -s "$p" >/dev/null 2>&1 || PKGS="$PKGS $p"; done
if [ -n "$PKGS" ]; then
  apt-get update -qq
  # shellcheck disable=SC2086
  apt-get install -y -qq $PKGS >/dev/null
fi
if [ ! -x /usr/lib/postgresql/17/bin/postgres ]; then
  install -d /usr/share/postgresql-common/pgdg
  PGK=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
  PGDG=https://apt.postgresql.org/pub/repos/apt
  if ! fetch https://www.postgresql.org/media/keys/ACCC4CF8.asc "$PGK" 2>/dev/null; then
    warn "PostgreSQL's site refuses HTTPS here: its repository is used over HTTP (its key is checked below, apt checks every package)"
    PGDG=http://apt.postgresql.org/pub/repos/apt
    curl -fsSL --retry 3 -o "$PGK" "$PGDG/ACCC4CF8.asc" || die "the PostgreSQL repository cannot be reached from this server"
  fi
  install -d -m 700 "$T/gpg"
  [ "$(gpg --homedir "$T/gpg" --show-keys --with-colons "$PGK" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')" = B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8 ] ||
    die "the PostgreSQL repository key is not the expected one (B97B0AFC...ACCC4CF8): download stopped"
  echo "deb [signed-by=$PGK] $PGDG $(os VERSION_CODENAME)-pgdg main" > /etc/apt/sources.list.d/pgdg.list
  apt-get update -qq
  apt-get install -y -qq postgresql-17 >/dev/null
fi

# ---- user, folders ----
id nexpanel >/dev/null 2>&1 || useradd --system --home $ROOT --shell /usr/sbin/nologin nexpanel
install -d -o nexpanel -g nexpanel $ROOT $ROOT/bin $ROOT/web $ROOT/ministra
install -d -m 750 -o nexpanel -g nexpanel /var/lib/nexpanel
# private data (Valkey files, database backups): owner only, also fixed on servers installed before
install -d -m 700 -o nexpanel -g nexpanel /var/lib/nexpanel-valkey /var/backups/nexpanel /var/lib/nexpanel/backups
chmod -R go-rwx /var/lib/nexpanel-valkey /var/backups/nexpanel /var/lib/nexpanel/backups
install -d -m 700 -o nexpanel -g nexpanel /var/lib/nexpanel/ssh
install -d -m 750 -o nexpanel -g nexpanel /var/lib/nexpanel/modules
install -d -m 755 -o nexpanel -g nexpanel /var/lib/nexpanel/logos
install -d -m 755 /var/lib/nexpanel/acme /var/lib/nexpanel/acme/.well-known /var/lib/nexpanel/acme/.well-known/acme-challenge
install -d -m 750 -o root -g nexpanel /etc/nexpanel /etc/nexpanel/tls
install -d -m 750 -o nexpanel -g nexpanel /var/lib/nexpanel/update /var/lib/nexpanel/action
install -d -m 755 /var/lib/nexpanel-update /var/lib/nexpanel-action

gen() { head -c 96 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
if [ ! -f "$ENV_FILE" ]; then
  IP=$(curl -4fs --max-time 5 https://api.ipify.org || curl -4fs --max-time 5 http://api.ipify.org || true)
  [ -n "$IP" ] || IP=$(hostname -I | awk '{print $1}')
  cat > "$ENV_FILE" <<EOF
NP_DB_HOST=127.0.0.1
NP_DB_PORT=5432
NP_DB_NAME=nexpanel
NP_DB_USER=nexpanel
NP_DB_PASS=$(gen 32)
NP_KV_HOST=127.0.0.1
NP_KV_PORT=6390
NP_KV_PASS=$(gen 32)
NP_HTTP_PORT=25500
NP_PANEL_URL=http://127.0.0.1:25500
NP_EDGE_PORT=$HTTP_PORT
NP_TLS_PORT=$HTTPS_PORT
NP_CTRL_ADDR=127.0.0.1:25501
NP_CTRL_URL=http://127.0.0.1:25501
NP_INTERNAL_KEY=$(gen 40)
NP_WEB_DIR=$ROOT/web
NP_PUBLIC_IP=$IP
NP_NODE_ID=1
NP_ACME_WEBROOT=/var/lib/nexpanel/acme
NP_ADMIN_USER=$ADMIN_USER
NP_ADMIN_PASS=$(gen 16)
NP_MEMLIMIT_MB=auto
NP_UPDATE_REPO=$REPO
HOME=$ROOT
EOF
  chgrp nexpanel "$ENV_FILE"; chmod 640 "$ENV_FILE"
fi
grep -q '^NP_UPDATE_REPO=' "$ENV_FILE" || echo "NP_UPDATE_REPO=$REPO" >> "$ENV_FILE"
set -a
# shellcheck source=/dev/null
. "$ENV_FILE"
set +a
COOKIE_FILE=/etc/nexpanel/cookie
[ -s $COOKIE_FILE ] || { gen 40 > $COOKIE_FILE; chgrp nexpanel $COOKIE_FILE; chmod 640 $COOKIE_FILE; }

# ---- PostgreSQL ----
say "Preparing the database"
systemctl enable --now postgresql >/dev/null
PGV=$(ls /etc/postgresql | sort -n | tail -1)
CONF=/etc/postgresql/$PGV/main/conf.d/nexpanel.conf
MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
if [ ! -f "$CONF" ]; then
  SB=$(( MEM_MB / 4 )); [ $SB -gt 8192 ] && SB=8192; [ $SB -lt 128 ] && SB=128
  cat > "$CONF" <<EOF
listen_addresses = 'localhost'
max_connections = 200
shared_buffers = ${SB}MB
effective_cache_size = $(( MEM_MB * 3 / 4 ))MB
work_mem = 16MB
maintenance_work_mem = 512MB
wal_compression = on
random_page_cost = 1.1
jit = off
effective_io_concurrency = 200
max_wal_size = 4GB
min_wal_size = 512MB
idle_in_transaction_session_timeout = 60s
shared_preload_libraries = 'pg_stat_statements'
pg_stat_statements.track = top
EOF
  systemctl restart postgresql
  sleep 2
fi
psql_admin() { sudo -u postgres psql -qtAX "$@"; }
psql_admin -c "SELECT 1 FROM pg_roles WHERE rolname='nexpanel'" | grep -q 1 || psql_admin -c "CREATE ROLE nexpanel LOGIN PASSWORD '$NP_DB_PASS'"
psql_admin -c "SELECT 1 FROM pg_database WHERE datname='nexpanel'" | grep -q 1 || psql_admin -c "CREATE DATABASE nexpanel OWNER nexpanel"
psql_admin -d nexpanel -c "CREATE EXTENSION IF NOT EXISTS pg_trgm" -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements"
# tables, views, sequences and functions created by hand as another role go back to the panel, so it reads and backs up all of the base
psql_admin -d nexpanel <<'SQL' >/dev/null
DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT c.relname, c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname = 'public' AND c.relkind IN ('r','p','v','m','S','f')
             AND pg_get_userbyid(c.relowner) <> 'nexpanel'
             AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype IN ('a','e','i'))
  LOOP
    EXECUTE format('ALTER %s public.%I OWNER TO nexpanel',
      CASE r.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'S' THEN 'SEQUENCE' WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END, r.relname);
  END LOOP;
  FOR r IN SELECT p.oid::regprocedure AS f FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
           WHERE n.nspname = 'public' AND pg_get_userbyid(p.proowner) <> 'nexpanel'
             AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER ROUTINE %s OWNER TO nexpanel', r.f);
  END LOOP;
END $$;
SQL
FRESH_DB=0
[ "$(PGPASSWORD=$NP_DB_PASS psql -qtAX -h 127.0.0.1 -U nexpanel -d nexpanel -c "SELECT to_regclass('public.servers') IS NULL")" = t ] && FRESH_DB=1
if ! OUT=$(PGPASSWORD=$NP_DB_PASS psql -q -h 127.0.0.1 -U nexpanel -d nexpanel -v ON_ERROR_STOP=1 -f "$R/db/schema.sql" 2>&1); then
  echo "$OUT" | grep -vi notice | tail -5
  die "the database schema could not be applied"
fi
# kept: a backup of an older version restored from the Backups page gets the tables of this one
install -D -m 644 "$R/db/schema.sql" $ROOT/db/schema.sql
if [ "$FRESH_DB" = 1 ]; then
  # the main server row is created at first start from these settings
  PGPASSWORD=$NP_DB_PASS psql -q -h 127.0.0.1 -U nexpanel -d nexpanel -c \
    "INSERT INTO settings(key, value) VALUES ('edge_port', '$NP_EDGE_PORT'::jsonb), ('https_port', '$NP_TLS_PORT'::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value"
fi

# ---- Valkey (sessions, live connections, cache) ----
KV_NEW=0
KV_BIN=$ROOT/bin/valkey-server
kv_ver() { { "$1" --version 2>/dev/null || true; } | sed -n 's/.* v=\([0-9.]*\).*/\1/p'; }
CUR_KV=$( (systemctl cat nexpanel-valkey 2>/dev/null || true) | sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' | head -1)
CUR_KV_V=""; [ -n "$CUR_KV" ] && [ -x "$CUR_KV" ] && CUR_KV_V=$(kv_ver "$CUR_KV")
if [ -n "$CUR_KV_V" ] && [ "$(printf '%s\n%s\n' "$CUR_KV_V" "$(kv_ver "$R/bin/valkey-server")" | sort -V | tail -1)" = "$CUR_KV_V" ]; then
  # keep the Valkey in use when it is the same or newer: its data files may not open in an older version
  KV_BIN=$CUR_KV
elif ! cmp -s "$R/bin/valkey-server" $ROOT/bin/valkey-server; then
  install -m 755 "$R/bin/valkey-server" $ROOT/bin/valkey-server.new && mv -f $ROOT/bin/valkey-server.new $ROOT/bin/valkey-server
  KV_NEW=1
fi
KV_MEM=$(( MEM_MB / 8 )); [ $KV_MEM -gt 2048 ] && KV_MEM=2048; [ $KV_MEM -lt 256 ] && KV_MEM=256
cat > "$T/valkey.conf" <<EOF
bind 127.0.0.1
port $NP_KV_PORT
protected-mode yes
requirepass $NP_KV_PASS
dir /var/lib/nexpanel-valkey
appendonly yes
appendfsync everysec
maxmemory ${KV_MEM}mb
maxmemory-policy volatile-lru
supervised systemd
save 300 100
EOF
KV_RESTART=0
# an existing configuration is kept on update (your own tuning stays)
[ -f /etc/nexpanel/valkey.conf ] || { install -m 640 -o root -g nexpanel "$T/valkey.conf" /etc/nexpanel/valkey.conf; KV_RESTART=1; }
chown nexpanel:nexpanel /var/lib/nexpanel-valkey

# ---- services ----
cat > /etc/systemd/system/nexpanel-valkey.service <<EOF
[Unit]
Description=NexPanel Valkey (in-memory store)
After=network.target
[Service]
Type=simple
User=nexpanel
Group=nexpanel
UMask=0077
ExecStart=$KV_BIN /etc/nexpanel/valkey.conf
Restart=always
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/nexpanel-panel.service <<EOF
[Unit]
Description=NexPanel control plane (Erlang/OTP)
After=network.target postgresql.service nexpanel-valkey.service
Wants=postgresql.service nexpanel-valkey.service
[Service]
User=nexpanel
Group=nexpanel
EnvironmentFile=$ENV_FILE
Environment=ERL_EPMD_ADDRESS=127.0.0.1
ExecStart=$ROOT/panel/bin/nexpanel foreground
Restart=always
RestartSec=2
LimitNOFILE=200000
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/nexpanel-stream.service <<EOF
[Unit]
Description=NexPanel streaming engine (Go)
After=network.target nexpanel-panel.service
[Service]
User=nexpanel
Group=nexpanel
EnvironmentFile=$ENV_FILE
ExecStart=$ROOT/bin/nexstream
Restart=always
RestartSec=1
NotifyAccess=all
ExecReload=/bin/kill -USR2 \$MAINPID
RuntimeDirectory=nexpanel-stream
LimitNOFILE=500000
AmbientCapabilities=CAP_NET_BIND_SERVICE
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/nexpanel-cert.service <<'EOF'
[Unit]
Description=NexPanel certificate renewal
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/np-cert.sh renew
EOF
cat > /etc/systemd/system/nexpanel-cert.timer <<'EOF'
[Unit]
Description=NexPanel certificate renewal (daily)
[Timer]
OnCalendar=*-*-* 04:17:00
RandomizedDelaySec=1800
Persistent=true
[Install]
WantedBy=timers.target
EOF
install -m 755 -o root -g root "$R/deploy/np-cert.sh" /usr/local/sbin/np-cert.sh
# the system packages a module needs (accepted by the admin in its safety check)
install -m 755 -o root -g root "$R/deploy/np-modpkg.sh" /usr/local/sbin/np-modpkg.sh
# one-click updates: the panel drops a request file, systemd starts the updater as root
install -m 755 -o root -g root "$R/deploy/nexpanel-update.sh" /usr/local/sbin/nexpanel-update
# admin password reset, by root on this server only (never started by the panel: not a route, not in sudoers)
install -m 700 -o root -g root "$R/deploy/nexpanel-reset-admin.sh" /usr/local/sbin/nexpanel-reset-admin
cat > /etc/systemd/system/nexpanel-update.path <<'EOF'
[Unit]
Description=NexPanel update requests from the panel
[Path]
PathExists=/var/lib/nexpanel/update/request
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/nexpanel-update.service <<'EOF'
[Unit]
Description=NexPanel update
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nexpanel-update
TimeoutStartSec=45min
EOF
# server tools (Restart services / Reboot / Reinstall in Servers): same request-file mechanism
install -m 755 -o root -g root "$R/deploy/nexpanel-action.sh" /usr/local/sbin/nexpanel-action
cat > /etc/systemd/system/nexpanel-action.path <<'EOF'
[Unit]
Description=NexPanel server tool requests from the panel
[Path]
PathExists=/var/lib/nexpanel/action/request
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/nexpanel-action.service <<'EOF'
[Unit]
Description=NexPanel server tool
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nexpanel-action
TimeoutStartSec=45min
EOF
echo 'nexpanel ALL=(root) NOPASSWD: /usr/local/sbin/np-cert.sh, /usr/local/sbin/np-modpkg.sh' > /etc/sudoers.d/nexpanel
chmod 440 /etc/sudoers.d/nexpanel
visudo -cf /etc/sudoers.d/nexpanel >/dev/null || die "sudoers check failed"
# network limits: only raised, never lowered (a server shared with XC_VM keeps its own tuning)
SYSCTL=""
for kv in "net.core.somaxconn=65535" "net.core.rmem_max=16777216" "net.core.wmem_max=16777216" \
          "net.ipv4.tcp_rmem=4096 87380 16777216" "net.ipv4.tcp_wmem=4096 65536 16777216" "fs.file-max=2097152"; do
  k=${kv%%=*}; v=${kv#*=}
  cur=$( { sysctl -n "$k" 2>/dev/null || true; } | awk '{print $NF}')
  if [ -z "$cur" ] || [ "$cur" -le "${v##* }" ]; then
    SYSCTL+="$k=$v"$'\n'
    sysctl -qw "$k=$v" >/dev/null 2>&1 || true
  fi
done
printf '%s' "$SYSCTL" > /etc/sysctl.d/90-nexpanel.conf

# ---- NexPanel files ----
say "Installing NexPanel $NEW_VERSION"
rm -rf $ROOT/panel.new && cp -a "$R/panel" $ROOT/panel.new
VMARGS=$( { ls $ROOT/panel.new/releases/*/vm.args 2>/dev/null || true; } | head -1)
if [ -n "$VMARGS" ]; then
  sed -i "s/^-setcookie .*/-setcookie $(cat $COOKIE_FILE)/" "$VMARGS"
  grep -q inet_dist_use_interface "$VMARGS" || echo '-kernel inet_dist_use_interface {127,0,0,1}' >> "$VMARGS"
fi
chown -R nexpanel:nexpanel $ROOT/panel.new
# vm.args holds the node cookie (it opens the panel's Erlang node): owner only
chmod 600 $ROOT/panel.new/releases/*/vm.args $ROOT/panel/releases/*/vm.args 2>/dev/null || true
# ---- NexPanel closed core (np_core): checked on this system BEFORE the switch, the way the panel runs it
# (embedded mode, no ~/.erlang): a broken core aborts the update and the running panel keeps serving ----
CORE_ERL=$( { ls "$ROOT"/panel.new/erts-*/bin/erl 2>/dev/null || true; } | head -1)
CORE_EBIN=$( { ls -d "$ROOT"/panel.new/lib/nexpanel-*/ebin 2>/dev/null || true; } | head -1)
CORE_CRYPTO=$( { ls -d "$ROOT"/panel.new/lib/crypto-*/ebin 2>/dev/null || true; } | head -1)
[ -n "$CORE_ERL" ] && [ -n "$CORE_EBIN" ] && [ -n "$CORE_CRYPTO" ] && [ -f "$CORE_EBIN/np_core.beam" ] \
  || die "the panel release is incomplete (NexPanel core missing) — update aborted, nothing was changed"
CORE_RUN=("$CORE_ERL" -noshell -boot no_dot_erlang -mode embedded -pa "$CORE_EBIN" -pa "$CORE_CRYPTO" -eval)
# a core build of 1.2.153-1.2.155 could take NP_INTERNAL_KEY out of the env: read it back (same key) from the sealed store
if ! grep -q '^NP_INTERNAL_KEY=' "$ENV_FILE" && [ -s /var/lib/nexpanel/np_core.sealed ]; then
  K=$(env -u NP_INTERNAL_KEY "${CORE_RUN[@]}" 'try {module,np_core}=code:load_file(np_core), ok=np_core:boot(), K=np_core:reveal(), true=is_binary(K), io:put_chars(K), halt(0) catch _:_ -> halt(3) end' 2>/dev/null) || K=""
  [[ "$K" =~ ^[A-Za-z0-9]{32,128}$ ]] || die "NP_INTERNAL_KEY is missing from $ENV_FILE and could not be read back from the sealed store — update aborted, the running panel keeps serving and nothing was changed"
  printf '\nNP_INTERNAL_KEY=%s\n' "$K" >> "$ENV_FILE"; unset K
  say "restored NP_INTERNAL_KEY in $ENV_FILE"
fi
CORE_KEY=$(sed -n 's/^NP_INTERNAL_KEY=//p' "$ENV_FILE" | tail -1 | tr -d "\"'")
# loads, signs stream tokens byte-identical to the engines (HMAC-SHA256 with the internal key) and stamps the pages
if ! env NP_INTERNAL_KEY="$CORE_KEY" NP_CORE_SEALED="$T/core.sealed" "${CORE_RUN[@]}" 'try
    {module,np_core}=code:load_file(np_core), {module,crypto}=code:load_file(crypto), ok=np_core:boot(),
    K=list_to_binary(os:getenv("NP_INTERNAL_KEY")), M= <<"relay:1:2">>, H=binary:encode_hex(crypto:mac(hmac,sha256,K,M),lowercase),
    H=np_core:mac_hex(<<>>,M), true=binary:part(H,0,32)=:=np_core:mac_hex32(<<>>,M),
    true=np_core:mac_hex(<<"k">>,M)=:=binary:encode_hex(crypto:mac(hmac,sha256,<<"k">>,M),lowercase),
    P=np_core:stamp(<<"<html><head></head><body></body></html>">>,<<"C">>),
    true=binary:match(P,<<"np-powered-by">>)=/=nomatch, true=binary:match(P,<<"window.NP_CODE">>)=/=nomatch, halt(0)
  catch C:R:S -> io:format("~p:~p ~p~n",[C,R,S]), halt(3) end' > "$T/core-selftest.log" 2>&1; then
  die "the NexPanel core self-test failed on this system: $(head -c 300 "$T/core-selftest.log" | tr '\n' ' ') — update aborted, the running panel keeps serving and nothing was changed"
fi
unset CORE_KEY

PREV_VERSION=$(cat $ROOT/VERSION 2>/dev/null || echo "?")
rm -rf $ROOT/panel.old
[ -d $ROOT/panel ] && mv $ROOT/panel $ROOT/panel.old
mv $ROOT/panel.new $ROOT/panel
# the engine is replaced only when its code changed (build id = hash of its sources): else it keeps running and its
# channels stay connected to their sources
STREAM_CHANGED=1
if [ -f $ROOT/bin/nexstream ] && cmp -s "$R/bin/nexstream" $ROOT/bin/nexstream; then STREAM_CHANGED=0; fi
if [ -f $ROOT/bin/nexstream ] && [ -s "$R/bin/nexstream.build" ] && cmp -s "$R/bin/nexstream.build" $ROOT/bin/nexstream.build; then STREAM_CHANGED=0; fi
if [ "$STREAM_CHANGED" = 1 ] && [ -f $ROOT/bin/nexstream ]; then
  cp -p $ROOT/bin/nexstream $ROOT/bin/nexstream.prev
  if [ -f $ROOT/bin/nexstream.build ]; then cp -p $ROOT/bin/nexstream.build $ROOT/bin/nexstream.build.prev; else rm -f $ROOT/bin/nexstream.build.prev; fi
fi
if [ "$STREAM_CHANGED" = 1 ]; then install -o nexpanel -g nexpanel -m 755 "$R/bin/nexstream" $ROOT/bin/nexstream.new && mv -f $ROOT/bin/nexstream.new $ROOT/bin/nexstream; fi
if [ -s "$R/bin/nexstream.build" ] && { [ "$STREAM_CHANGED" = 1 ] || cmp -s "$R/bin/nexstream" $ROOT/bin/nexstream; }; then install -o nexpanel -g nexpanel -m 644 "$R/bin/nexstream.build" $ROOT/bin/nexstream.build; fi
# GPU transcoder (beta), used by the engine only after its own test on a server with a GPU
if [ -f "$R/bin/nexstream-gpu" ]; then install -o nexpanel -g nexpanel -m 755 "$R/bin/nexstream-gpu" $ROOT/bin/nexstream-gpu.new && mv -f $ROOT/bin/nexstream-gpu.new $ROOT/bin/nexstream-gpu; fi
for g in render video; do getent group $g >/dev/null 2>&1 && { usermod -aG $g nexpanel 2>/dev/null || warn "could not add nexpanel to the $g group (GPU transcoding only)"; }; done
rm -rf $ROOT/web.new && cp -a "$R/web" $ROOT/web.new && chown -R nexpanel:nexpanel $ROOT/web.new
rm -rf $ROOT/web.old && mv $ROOT/web $ROOT/web.old && mv $ROOT/web.new $ROOT/web && rm -rf $ROOT/web.old
# MAG portal pages: replaced on each update; the box profile and texts (profile.json, lang.json) are kept
if [ -d "$R/ministra" ]; then
  rm -rf $ROOT/ministra.new && cp -a "$R/ministra" $ROOT/ministra.new
  for f in profile lang; do
    if [ -f $ROOT/ministra/$f.json ]; then cp -p $ROOT/ministra/$f.json $ROOT/ministra.new/$f.json; fi
  done
  chown -R nexpanel:nexpanel $ROOT/ministra.new
  rm -rf $ROOT/ministra.old && mv $ROOT/ministra $ROOT/ministra.old && mv $ROOT/ministra.new $ROOT/ministra && rm -rf $ROOT/ministra.old
fi
for f in profile lang; do
  [ -f $ROOT/ministra/$f.json ] || install -o nexpanel -g nexpanel -m 644 "$R/deploy/ministra_$f.json" $ROOT/ministra/$f.json
done
install -d $ROOT/src/deploy && install -m 755 "$R/deploy/importdb.sh" $ROOT/src/deploy/importdb.sh

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
  ufw allow "$NP_EDGE_PORT"/tcp >/dev/null; ufw allow "${NP_TLS_PORT:-443}"/tcp >/dev/null
  say "Firewall: ports $NP_EDGE_PORT and ${NP_TLS_PORT:-443} opened"
fi

# ---- start ----
systemctl daemon-reload
OUT=$(systemctl enable nexpanel-valkey nexpanel-panel nexpanel-stream nexpanel-cert.timer nexpanel-update.path nexpanel-action.path 2>&1) \
  || die "the NexPanel services could not be enabled: $(printf '%s' "$OUT" | tail -3 | tr '\n' ' ')"
if [ "$KV_NEW" = 1 ] || [ "$KV_RESTART" = 1 ] || ! systemctl is-active -q nexpanel-valkey; then systemctl restart nexpanel-valkey; fi
systemctl start nexpanel-cert.timer nexpanel-update.path nexpanel-action.path
T0=$(date +%s)
systemctl restart nexpanel-panel
for _ in $(seq 1 60); do curl -fs -o /dev/null "http://127.0.0.1:$NP_HTTP_PORT/api/info" && break; sleep 1; done
sleep 2
# a real page (index served through the core, with the "Powered by NexPanel" line), not only /api/info
np_page_ok() {
  local c
  c=$(sudo -u postgres psql -qtAX -d nexpanel -c "SELECT code FROM access_codes WHERE enabled ORDER BY id LIMIT 1" 2>/dev/null | head -1)
  curl -fs -m 15 "http://127.0.0.1:$NP_HTTP_PORT/${c:+$c/}" 2>/dev/null | grep -q 'np-powered-by'
}
if ! curl -fs -o /dev/null "http://127.0.0.1:$NP_HTTP_PORT/api/info" || ! np_page_ok \
   || journalctl -u nexpanel-panel --since "@$T0" --no-pager 2>/dev/null | grep -q 'np_core unavailable\|np_core: internal key not loaded'; then
  if [ -d $ROOT/panel.old ]; then
    warn "the panel did not come up correctly — restoring the previous version so your server stays online"
    rm -rf $ROOT/panel.broken; mv $ROOT/panel $ROOT/panel.broken 2>/dev/null || true; mv $ROOT/panel.old $ROOT/panel
    echo "$PREV_VERSION" > $ROOT/VERSION
    systemctl restart nexpanel-panel
    for _ in $(seq 1 60); do curl -fs -o /dev/null "http://127.0.0.1:$NP_HTTP_PORT/api/info" && break; sleep 1; done
    curl -fs -o /dev/null "http://127.0.0.1:$NP_HTTP_PORT/api/info" \
      && die "update to $NEW_VERSION failed; the previous version $PREV_VERSION was restored and your panel is back online (journalctl -u nexpanel-panel -n 50)"
  fi
  die "the panel did not start: journalctl -u nexpanel-panel -n 50"
fi
if [ "$STREAM_CHANGED" = 1 ] && systemctl is-active -q nexpanel-stream && np_can_handover nexpanel-stream; then
  say "Streaming engine: seamless switch (viewers stay connected; the previous engine keeps the others up to 1 h)"
  TH=$(date +%s)
  if ! np_handover nexpanel-stream; then
    # an engine started without the internal key in its environment (it gets it from the panel's core) and older than
    # 1.6.39 cannot hand over its viewers: the new engine is started in its place
    if journalctl -u nexpanel-stream --since "@$TH" --no-pager 2>/dev/null | grep -q 'previous engine did not hand over (peer engine answered 403)'; then
      warn "the running streaming engine could not hand over its viewers (started without the internal key): restarting it on the new version, its viewers reconnect in a few seconds"
      systemctl restart nexpanel-stream
    else
      [ -f $ROOT/bin/nexstream.prev ] && cp -p $ROOT/bin/nexstream.prev $ROOT/bin/nexstream.new && mv -f $ROOT/bin/nexstream.new $ROOT/bin/nexstream
      if [ -f $ROOT/bin/nexstream.build.prev ]; then cp -p $ROOT/bin/nexstream.build.prev $ROOT/bin/nexstream.build; else rm -f $ROOT/bin/nexstream.build; fi
      die "the new streaming engine did not take over: the previous one keeps serving every viewer (nothing was cut). journalctl -u nexpanel-stream -n 80"
    fi
  fi
elif [ "$STREAM_CHANGED" = 1 ] || ! systemctl is-active -q nexpanel-stream; then
  [ "$STREAM_CHANGED" = 1 ] && say "Streaming engine: restarted (the next updates switch it without cutting viewers)"
  systemctl restart nexpanel-stream
else
  say "Streaming engine: unchanged in this version, left running (channels stay connected to their sources)"
fi
# the version is written once the panel AND its engine run it: after a stopped update the panel runs this update again
# (Updates page) before it touches any other server, which gets the engine of the main server
echo "$NEW_VERSION" > $ROOT/VERSION

# ---- SSH guard (Security center): a root copy of the engine that reads the SSH logins and blocks brute force
# in its own firewall table (fail2ban, ufw and the other tables are left alone); stopping it removes the table ----
cmp -s $ROOT/bin/nexstream $ROOT/bin/nexguard || { install -m 755 $ROOT/bin/nexstream $ROOT/bin/nexguard.new && mv -f $ROOT/bin/nexguard.new $ROOT/bin/nexguard; }
cat > /etc/systemd/system/nexpanel-sshguard.service <<EOF
[Unit]
Description=NexPanel SSH guard (Security center: SSH brute force)
After=network-online.target nexpanel-stream.service
[Service]
EnvironmentFile=$ENV_FILE
ExecStart=$ROOT/bin/nexguard
Restart=always
RestartSec=5
ExecStopPost=-/usr/sbin/nft delete table inet nexpanel_guard
NoNewPrivileges=yes
ProtectHome=read-only
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable nexpanel-sshguard >/dev/null 2>&1 || warn "SSH guard not enabled at boot: systemctl enable nexpanel-sshguard"
if systemctl restart nexpanel-sshguard; then say "SSH guard: running (SSH brute force is blocked on every server, see the Security center)"; else warn "SSH guard did not start: journalctl -u nexpanel-sshguard -n 30"; fi
sleep 2
systemctl is-active -q nexpanel-stream || die "the streaming engine did not start: journalctl -u nexpanel-stream -n 50"

if [ "$BACKUP_READER" = 1 ]; then
  say "Installing the backup reader (import of XC_VM / XUI backup files)"
  bash $ROOT/src/deploy/importdb.sh >/dev/null 2>&1 || warn "backup reader not installed: importing a backup file is unavailable (SSH import still works)"
fi

PORT_SUFFIX=":$NP_EDGE_PORT"; [ "$NP_EDGE_PORT" = 80 ] && PORT_SUFFIX=""
# the login is shown until someone signs in (also when an installation that stopped is run again)
NOBODY_IN=$(PGPASSWORD=$NP_DB_PASS psql -qtAX -h 127.0.0.1 -U nexpanel -d nexpanel -c "SELECT count(*) = 0 FROM users WHERE last_login IS NOT NULL" 2>/dev/null || echo f)
LAN_IP=$( { hostname -I 2>/dev/null || true; } | awk '{print $1}')
echo
say "NexPanel $NEW_VERSION is running"
echo "   Panel:     http://${NP_PUBLIC_IP:-<server-ip>}$PORT_SUFFIX/"
# a VM or a server behind a router: its own address on the local network
[ -n "$LAN_IP" ] && [ "$LAN_IP" != "${NP_PUBLIC_IP:-}" ] && echo "              http://$LAN_IP$PORT_SUFFIX/   (from the local network)"
if [ "$MODE" = install ] || [ "$NOBODY_IN" = t ]; then
  echo "   Login:     ${NP_ADMIN_USER:-admin}"
  echo "   Password:  ${NP_ADMIN_PASS:-see NP_ADMIN_PASS in $ENV_FILE}   (change it in My Account; also in $ENV_FILE)"
  echo "   Forgot it later? On this server, as root: nexpanel-reset-admin"
elif [ "$NOBODY_IN" = f ] && grep -q '^NP_ADMIN_PASS=.' "$ENV_FILE"; then
  # someone signed in: the first password is not kept in clear on the server any longer
  sed -i 's/^NP_ADMIN_PASS=.*/NP_ADMIN_PASS=/' "$ENV_FILE"
fi
echo "   Ports:     HTTP $NP_EDGE_PORT, HTTPS ${NP_TLS_PORT:-443} (change them in Servers > Edit server)"
echo "   Updates:   Updates page in the panel (or run this installer again)"
