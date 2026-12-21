#!/usr/bin/env bash
# Start Db2 and wait until it is ready.
#
#   ./start-db2.sh                  start the container, wait for Db2
#   ./start-db2.sh --sample         same, then create IBM's SAMPLE database if missing
#   ./start-db2.sh --sample NAME    same, with another name for the sample database
#
# Sample configuration: if config/<NAME>.dbcfg exists (else config/SAMPLE.dbcfg),
# the sample database is created with its territory and then gets its
# parameters via ./dbcfg.sh apply - on an existing database as well.
#
# On an empty DB2_DATA_DIR the first start creates the instance
# (DB2_INSTANCE_NAME), without databases - create those with --sample or
# ./dbcfg.sh create. After that every start re-attaches the same instance.
# One container runs one instance - see README.md, "One container per instance".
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
SAMPLE=false
SAMPLE_NAME=SAMPLE
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sample)
      SAMPLE=true; shift
      if [[ $# -gt 0 && "$1" != --* ]]; then SAMPLE_NAME=$1; shift; fi ;;
    *) echo "Usage: $0 [--sample [NAME]]" >&2; exit 2 ;;
  esac
done
SAMPLE_NAME=${SAMPLE_NAME^^}
if [[ ! "$SAMPLE_NAME" =~ ^[A-Z@#$][A-Z0-9@#$_]{0,7}$ ]]; then
  echo "Invalid database name '$SAMPLE_NAME' (1-8 characters, letters/digits/_@#\$)" >&2; exit 2
fi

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

# --- Checks -----------------------------------------------------------------
mkdir -p "$DB2_DATA_DIR" "$DB2_BACKUP_DIR"

case "${DB2INST1_PASSWORD:-}" in
  "ChangeMe_Db2!"|"$INST"|"")
    echo "WARNING: DB2INST1_PASSWORD in .env is weak (example value or same as the user name)." ;;
esac
if [[ -z "${DB2APP_PASSWORD:-}" ]]; then
  echo "NOTE: DB2APP_PASSWORD in .env is empty - no application user (${DB2APP_USER:-db2app}) will be created."
fi

# --- Start ------------------------------------------------------------------
if running; then
  echo "== Container $C is already running"
else
  if [[ -z "$(ls -A "$DB2_DATA_DIR" 2>/dev/null)" ]]; then
    echo "== First start: $DB2_DATA_DIR is empty, creating instance $INST (takes a few minutes)"
  else
    echo "== Starting container $C"
  fi
  START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  "${COMPOSE[@]}" up -d
  wait_ready "$START"
fi

db2 "db2level" | grep -E 'Informational' || true

# --- Sample database --------------------------------------------------------
if $SAMPLE; then
  CFG=""
  for f in "config/$SAMPLE_NAME.dbcfg" config/SAMPLE.dbcfg; do
    if [[ -f "$f" ]]; then CFG=$f; break; fi
  done
  # db2sampl always creates UTF-8, IDENTITY, 8 KB pages. A file asking for
  # something else describes another kind of database: use dbcfg.sh create.
  if [[ -n "$CFG" ]]; then
    cs=$(sed -nE 's/^ *Database code set +=[ ]*([^ ]+).*/\1/p' "$CFG")
    ps=$(sed -nE 's/^ *Database page size +=[ ]*([0-9]+).*/\1/p' "$CFG")
    co=$(sed -nE 's/^ *Database collating sequence +=[ ]*([^ ]+).*/\1/p' "$CFG")
    if [[ "${cs^^}" != "UTF-8" || "$ps" != "8192" || "${co^^}" != "IDENTITY" ]]; then
      echo "ERROR: $CFG asks for code set $cs, page size $ps, collation $co." >&2
      echo "       db2sampl can only create UTF-8 / 8192 / IDENTITY. For a database with" >&2
      echo "       these settings use: ./dbcfg.sh create $SAMPLE_NAME $CFG" >&2
      exit 1
    fi
  fi
  if db2 "db2 list db directory" 2>/dev/null \
       | awk '/Database alias/ {print toupper($NF)}' | grep -x "$SAMPLE_NAME" >/dev/null; then
    echo "== Database $SAMPLE_NAME already exists - not creating it"
  else
    # db2sampl takes the territory from the client; the image has no German
    # (etc.) locale, so pass the file's region code via DB2TERRITORY.
    region=""
    if [[ -n "$CFG" ]]; then
      region=$(sed -nE 's/^ *Database country\/region code +=[ ]*([0-9]+).*/\1/p' "$CFG")
    fi
    echo "== Creating sample database $SAMPLE_NAME with db2sampl${region:+ (region code $region from $CFG)}"
    db2 "${region:+export DB2TERRITORY=$region; }db2sampl -name $SAMPLE_NAME"
  fi
  if [[ -n "$CFG" ]]; then
    echo "== Applying $CFG to $SAMPLE_NAME"
    ./dbcfg.sh apply "$SAMPLE_NAME" "$CFG" || echo "dbcfg.sh reported a problem - see above"
  fi
  db2 "db2 connect to $SAMPLE_NAME >/dev/null && db2 'select count(*) as employees from employee' && db2 connect reset >/dev/null"
fi

# --- Application user ---------------------------------------------------------
# OS users don't survive a new container; recreate it and grant it rights on
# every local database (incl. ones created since the container started).
if [[ -x custom/10-db2app-user.sh ]]; then
  echo "== Application user"
  "$ENGINE" exec "$C" /var/custom/10-db2app-user.sh || echo "Application user setup reported an error"
fi

echo "== Databases of instance $INST"
db2 "db2 list db directory" | awk '/Database alias/ {print "   " $NF}'
echo "== Db2 is ready on port ${DB2_PORT:-50000}"
