#!/usr/bin/env bash
# Update Db2 to the newest image while keeping the instance and databases.
#
#   ./update-db2.sh            pull newest image, recreate container, update DBs
#   ./update-db2.sh --backup   same, but take an offline backup of every
#                              database to ${DB2_BACKUP_DIR} first (recommended)
#
# Steps:
#   1. (optional) offline backup of all databases
#   2. pull the image; stop here if nothing changed
#   3. stop Db2 and remove the container (stop-db2.sh --down), start a new
#      one from the new image; with UPDATEAVAIL=YES IBM's entrypoint runs
#      db2iupdt / db2iupgrade on the instance found in /database
#   4. per database: UPGRADE DATABASE if it is from an older major release
#      (SQL5035N), then db2updvNN to apply fix pack catalog updates
set -euo pipefail
# Note: never use "grep -q" on a pipe here. It exits at the first match, the
# writer gets SIGPIPE (exit 141) and pipefail turns the match into a failure.
cd "$(dirname "$0")"

if [[ ! -f .env ]]; then
  echo "No .env found. Create it from the template: cp .env.example .env && chmod 600 .env" >&2
  exit 1
fi
# Read KEY=VALUE lines like compose does - never execute .env as shell code
# (values may contain spaces, commas, $ or quotes).
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ ^[[:space:]]*(#|$) || "$line" != *=* ]]; then continue; fi
  key=${line%%=*}; key=${key//[[:space:]]/}; val=${line#*=}
  if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
  if [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "$key=$val"; fi
done < .env
C=${DB2_CONTAINER_NAME:-db2}
INST=${DB2_INSTANCE_NAME:-db2inst1}
IMAGE=${DB2_IMAGE:-icr.io/db2_community/db2:latest}
BACKUP=false
[[ "${1:-}" == "--backup" ]] && BACKUP=true

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  ENGINE=docker; COMPOSE=(docker compose)
elif command -v docker >/dev/null 2>&1 && command -v docker-compose >/dev/null 2>&1; then
  ENGINE=docker; COMPOSE=(docker-compose)   # e.g. Synology Container Manager
elif command -v podman >/dev/null 2>&1; then
  ENGINE=podman
  if command -v podman-compose >/dev/null 2>&1; then COMPOSE=(podman-compose); else COMPOSE=(podman compose); fi
else
  echo "Neither docker nor podman found" >&2; exit 1
fi

db2() { "$ENGINE" exec "$C" su - "$INST" -c "$1"; }
running() { [[ "$("$ENGINE" inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" == "true" ]]; }
local_dbs() {
  # Databases cataloged as "Indirect" are local to this instance.
  db2 "db2 list db directory" | awk '
    /Database alias/ {a=$NF}
    /Directory entry type/ && $NF=="Indirect" {print a}'
}
# IBM prints "Setup has completed" BEFORE it runs the scripts in /var/custom
# (custom/). custom/99-done.sh runs last and prints the line below, so waiting
# for it means Db2 is up and all custom scripts have finished.
if [[ -x custom/99-done.sh ]]; then READY_LINE="Custom scripts completed"
else READY_LINE="Setup has completed"; fi
wait_ready() {
  echo "Waiting for Db2 setup and custom scripts to finish (see: $ENGINE logs -f $C)..."
  for _ in $(seq 1 180); do
    if "$ENGINE" logs --since "$1" "$C" 2>&1 | grep "$READY_LINE" >/dev/null; then return 0; fi
    if ! running; then echo "Container stopped unexpectedly"; "$ENGINE" logs --tail 50 "$C"; exit 1; fi
    sleep 10
  done
  echo "Timed out waiting for Db2 setup" >&2; exit 1
}

mkdir -p "$DB2_DATA_DIR" "$DB2_BACKUP_DIR"

if $BACKUP; then
  if running; then
    echo "== Offline backup of all databases to $DB2_BACKUP_DIR"
    for d in $(local_dbs); do
      db2 "db2 connect to $d >/dev/null && db2 quiesce database immediate force connections && db2 connect reset >/dev/null; \
           db2 deactivate db $d; db2 backup db $d to /backup compress without prompting; \
           db2 connect to $d >/dev/null && db2 unquiesce database; db2 connect reset >/dev/null"
    done
  else
    echo "Container not running - skipping backup (copy $DB2_DATA_DIR yourself if needed)"
  fi
fi

echo "== Pulling $IMAGE"
OLD_ID=$("$ENGINE" inspect -f '{{.Image}}' "$C" 2>/dev/null || true)
"$ENGINE" pull "$IMAGE"
NEW_ID=$("$ENGINE" image inspect -f '{{.Id}}' "$IMAGE")
if [[ -n "$OLD_ID" && "${OLD_ID#sha256:}" == "${NEW_ID#sha256:}" ]] && running; then
  echo "Container already runs the newest image - nothing to update."
  exit 0
fi

echo "== Stopping Db2 cleanly and removing the old container"
./stop-db2.sh --down

echo "== Starting container from the new image"
START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
"${COMPOSE[@]}" up -d
wait_ready "$START"

echo "== Updating databases"
LEVEL=$(db2 "db2level" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1)
UPDV="db2updv$(echo "$LEVEL" | sed -E 's/^v([0-9]+)\.([0-9]+).*/\1\2/')"
echo "Instance level: $LEVEL"
for d in $(local_dbs); do
  echo "-- $d"
  if db2 "db2 connect to $d" 2>&1 | grep SQL5035N >/dev/null; then
    echo "   upgrading database from an older release"
    db2 "db2 upgrade database $d"
  fi
  db2 "db2 connect reset >/dev/null 2>&1; $UPDV -d $d" || echo "   $UPDV reported a problem for $d - check output above"
done

# --- Application user ---------------------------------------------------------
# OS users don't survive a new container; recreate it and grant it rights on
# every local database (incl. ones created since the container started).
if [[ -x custom/10-db2app-user.sh ]]; then
  echo "== Application user"
  "$ENGINE" exec "$C" /var/custom/10-db2app-user.sh || echo "Application user setup reported an error"
fi

echo "== Done"
db2 "db2level" | grep -E 'Informational|Product'
"$ENGINE" image prune -f >/dev/null || true
