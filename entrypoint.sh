#!/usr/bin/env bash
# First-boot bootstrap for the inventory.local Frappe/ERPNext site on Railway.
#
# Two modes, chosen by which variables are present:
#
# 1. Fresh site: no BACKUP_* variables set
#    -> creates <SITE_NAME>, installs every app in APPS, sets admin password.
#
# 2. Migration: BACKUP_DB_URL (+ optional BACKUP_PRIVATE_FILES_URL /
#    BACKUP_PRIVATE_FILES_URL) set to reachable URLs of the files produced by
#    `bench --site inventory.local backup --with-files` on your machine.
#    -> creates a placeholder site, then force-restores your dump and file
#    archives over it, and re-applies ENCRYPTION_KEY so encrypted fields
#    (stored passwords, email credentials) keep decrypting.
#
# On every boot it rewrites common_site_config.json to point at Railway's
# MariaDB/Redis, runs `bench migrate`, then hands off to supervisord.

set -euo pipefail

BENCH=/home/frappe/frappe-bench
SITES=$BENCH/sites
cd "$BENCH"

# The volume hides the image's sites/ folder, so rebuild apps.txt on each boot.
mkdir -p "$SITES"
(echo frappe; ls -1 "$BENCH/apps" | grep -vx frappe) > "$SITES/apps.txt"

# Railway mounts the sites volume as root; the bench runs as user frappe.
# Running as root here (see Dockerfile): take ownership once, keep bench's
# home sane, then hand execution to supervisord which drops to user=frappe.
# chown uses NUMERIC uid/gid: the image carries the frappe user but not
# necessarily a group entry named "frappe" ("chown: invalid group").
if [ "$(id -u)" = "0" ]; then
  FRAPPE_UID=$(id -u frappe)
  FRAPPE_GID=$(id -g frappe)
  chown_frapped() { chown -R "$FRAPPE_UID:$FRAPPE_GID" "$@"; }
  mkdir -p "$SITES" "$BENCH/logs" || true
  chown_frapped "$SITES" "$BENCH/logs" || true
else
  chown_frapped() { :; }
fi
chown_frapped "$SITES/apps.txt" || true
export HOME=/home/frappe

# MariaDB on Railway's private network has no TLS; stop the client requiring it.
if [ "$(id -u)" = "0" ]; then
  printf '[client]\nskip-ssl\n' > /etc/my.cnf
  chmod 644 /etc/my.cnf
fi

# All bench invocations run as the frappe user (root runs would leave
# root-owned files in the sites volume and bench warns about root).
bench() {
  if [ "$(id -u)" = "0" ]; then
    su -p -s /bin/bash frappe -c "cd $BENCH && HOME=/home/frappe bench $*"
  else
    command bench "$@"
  fi
}

SITE_NAME="${SITE_NAME:-inventory.local}"
APPS="${APPS:-erpnext hrms insights payments}"

DB_HOST="${DB_HOST:-mariadb.railway.internal}"
DB_PORT="${DB_PORT:-3306}"
DB_ROOT_USER="${DB_ROOT_USER:-root}"
DB_ROOT_PASSWORD="${DB_ROOT_PASSWORD:?DB_ROOT_PASSWORD is required}"

REDIS_CACHE_URL="${REDIS_CACHE_URL:-redis://redis-cache.railway.internal:6379}"
REDIS_QUEUE_URL="${REDIS_QUEUE_URL:-redis://redis-queue.railway.internal:6379}"

HTTP_PORT="${PORT:-8080}"
MIGRATE_ON_BOOT="${MIGRATE_ON_BOOT:-1}"
RESET_ADMIN_PASSWORD="${RESET_ADMIN_PASSWORD:-0}"

log() { echo "[entrypoint] $*"; }

wait_for() { # host port label
  python3 - "$1" "$2" "$3" <<'PY'
import socket, sys, time
host, port, label = sys.argv[1], int(sys.argv[2]), sys.argv[3]
deadline = time.time() + 300
while time.time() < deadline:
    try:
        with socket.create_connection((host, port), timeout=3):
            print(f"[entrypoint] {label} is up")
            sys.exit(0)
    except OSError:
        time.sleep(3)
print(f"[entrypoint] timed out waiting for {label} at {host}:{port}")
sys.exit(1)
PY
}

wait_for_redis() { # url label  (never prints the password)
  local host port
  read -r host port < <(python3 -c 'import sys; from urllib.parse import urlparse; u = urlparse(sys.argv[1]); print(u.hostname, u.port or 6379)' "$1")
  wait_for "$host" "$port" "$2" || log "WARN: $2 unreachable at $host:$port"
}

write_common_config() {
  python3 - "$SITES/common_site_config.json" "$DB_HOST" "$DB_PORT" \
      "$REDIS_CACHE_URL" "$REDIS_QUEUE_URL" "$SITE_NAME" <<'PY'
import json, os, sys
path, db_host, db_port, cache, queue, site = sys.argv[1:7]
cfg = {}
if os.path.exists(path):
    with open(path) as f:
        try:
            cfg = json.load(f)
        except json.JSONDecodeError:
            cfg = {}
cfg.update({
    "db_host": db_host,
    "db_port": int(db_port),
    "redis_cache": cache,
    "redis_queue": queue,
    "redis_socketio": queue,
    "socketio_port": 9000,
    "default_site": site,
})
with open(path, "w") as f:
    json.dump(cfg, f, indent=1)
PY
}

# ---------------------------------------------------------------- infrastructure
log "script version 3"

wait_for "$DB_HOST" "$DB_PORT" "MariaDB"
wait_for_redis "$REDIS_CACHE_URL" "redis-cache"
wait_for_redis "$REDIS_QUEUE_URL" "redis-queue"

# Do NOT create the site folder here: bench new-site treats it as an existing site.
write_common_config
chown_frapped "$SITES/common_site_config.json" || true

# --------------------------------------------------------------------- the site
# A half-created site has a site_config.json but no core tables. Only if the
# database query succeeds AND finds no tabDefaultValue is the site rebuilt.
# The old folder is kept under a new name.
FORCE_ARG=""
CONF="$SITES/$SITE_NAME/site_config.json"

query_core_table_count() { # db_name -> prints count, exit status matters
  local db_name="$1"
  if command -v mariadb >/dev/null 2>&1; then
    MYSQL_PWD="$DB_ROOT_PASSWORD" mariadb -h "$DB_HOST" -P "$DB_PORT" -u "$DB_ROOT_USER" -N -B \
      -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db_name' AND table_name='tabDefaultValue'"
  elif [ -x "$BENCH/env/bin/python" ]; then
    "$BENCH/env/bin/python" - "$DB_HOST" "$DB_PORT" "$DB_ROOT_USER" "$DB_ROOT_PASSWORD" "$db_name" <<'PYQ'
import sys
import pymysql
host, port, user, password, db = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
conn = pymysql.connect(host=host, port=port, user=user, password=password,
                       connect_timeout=10, ssl=None)
with conn.cursor() as cur:
    cur.execute("SELECT COUNT(*) FROM information_schema.tables "
                "WHERE table_schema=%s AND table_name='tabDefaultValue'", (db,))
    print(cur.fetchone()[0])
conn.close()
PYQ
  else
    return 1
  fi
}

if [ -f "$CONF" ]; then
  DB_NAME=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["db_name"])' "$CONF")
  if TABLES=$(query_core_table_count "$DB_NAME"); then
    log "site database check: core table count = $TABLES"
    if [ "$TABLES" = "0" ]; then
      log "half-created site found: rebuilding it"
      mv "$SITES/$SITE_NAME" "$SITES/$SITE_NAME.failed-$(date +%s)"
      FORCE_ARG="--force"
    fi
  else
    log "WARN: could not check the site database; leaving the site as it is"
  fi
fi

if [ ! -f "$SITES/$SITE_NAME/site_config.json" ]; then
  # Remove the empty folders left by earlier boots (deletes empty dirs only).
  if [ -d "$SITES/$SITE_NAME" ]; then
    find "$SITES/$SITE_NAME" -type d -empty -delete
  fi

  INSTALL_ARGS=""
  for app in $APPS; do
    INSTALL_ARGS="$INSTALL_ARGS --install-app $app"
  done

  if [ -n "${BACKUP_DB_URL:-}" ]; then
    log "migration mode: creating placeholder site, then restoring backup"
    bench new-site "$SITE_NAME" \
      --db-root-password "$DB_ROOT_PASSWORD" \
      --admin-password "${ADMIN_PASSWORD:-admin}" \
      --no-mariadb-socket

    TMP=/tmp/site-backup
    mkdir -p "$TMP"
    curl -fsSL -o "$TMP/db.sql.gz" "$BACKUP_DB_URL"
    [ -n "${BACKUP_PUBLIC_FILES_URL:-}" ] \
      && curl -fsSL -o "$TMP/files-public.tar" "$BACKUP_PUBLIC_FILES_URL"
    [ -n "${BACKUP_PRIVATE_FILES_URL:-}" ] \
      && curl -fsSL -o "$TMP/files-private.tar" "$BACKUP_PRIVATE_FILES_URL"

    RESTORE_ARGS="--force"
    [ -f "$TMP/files-public.tar" ] && RESTORE_ARGS="$RESTORE_ARGS --with-public-files $TMP/files-public.tar"
    [ -f "$TMP/files-private.tar" ] && RESTORE_ARGS="$RESTORE_ARGS --with-private-files $TMP/files-private.tar"

    bench --site "$SITE_NAME" restore "$TMP/db.sql.gz" $RESTORE_ARGS
  else
    log "fresh mode: creating site $SITE_NAME and installing apps"
    bench new-site "$SITE_NAME" \
      --db-root-password "$DB_ROOT_PASSWORD" \
      --admin-password "${ADMIN_PASSWORD:-admin}" \
      --no-mariadb-socket $FORCE_ARG $INSTALL_ARGS
  fi

  if [ -n "${ENCRYPTION_KEY:-}" ]; then
    bench --site "$SITE_NAME" set-config encryption_key "$ENCRYPTION_KEY"
  fi
elif [ -n "${ENCRYPTION_KEY:-}" ]; then
  # Survive volume loss/reprovisions where the site already exists.
  bench --site "$SITE_NAME" set-config encryption_key "$ENCRYPTION_KEY" || true
fi

bench set-config -g default_site "$SITE_NAME"

# Assets: if the image build could not produce them (Railway builder is
# memory/time constrained), build them now, once, per app, and mark it done.
# Per-app + tolerant: hrms's "islands" frontend is known to fail in some
# builders, and one failing app must not leave frappe/erpnext unbuilt.
if [ ! -d "$SITES/assets" ] || [ ! -f "$SITES/assets/.docker-build-ok" ]; then
  log "building frontend assets (one-time, per app)"
  ok=1
  for app in $APPS frappe; do
    if bench build --app "$app"; then
      :
    else
      ok=0
      log "WARN: asset build failed for $app; retry later with: bench build --app $app"
    fi
  done
  if [ "$ok" = "1" ]; then
    mkdir -p "$SITES/assets"
    touch "$SITES/assets/.docker-build-ok"
  fi
fi

if [ "$MIGRATE_ON_BOOT" = "1" ]; then
  log "running bench migrate"
  bench --site "$SITE_NAME" migrate
fi

if [ "$RESET_ADMIN_PASSWORD" = "1" ]; then
  bench --site "$SITE_NAME" set-admin-password "${ADMIN_PASSWORD:-admin}"
fi

# --------------------------------------------------------------------- nginx
NGINX_CONF=$BENCH/nginx-rendered.conf
sed -e "s#__PORT__#${HTTP_PORT}#g" \
    -e "s#__SITE_NAME__#${SITE_NAME}#g" \
    -e "s#__BENCH__#${BENCH}#g" \
    /opt/nginx-app.conf.template > "$NGINX_CONF"
chmod 644 "$NGINX_CONF"

# Anything bench wrote as root inside the volume must belong to frappe again
# before supervisord's processes (running as frappe) read and write it.
chown_frapped "$SITES" "$BENCH/logs" "$NGINX_CONF" || true

# Tell supervisord where the rendered nginx config lives.
export NGINX_RENDERED_CONF="$NGINX_CONF"
export SITE_NAME

log "handing off to supervisord"
exec "$@"
