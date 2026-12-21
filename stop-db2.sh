#!/usr/bin/env bash
# Stop Db2 cleanly, then stop the container.
#
#   ./stop-db2.sh          db2stop, then stop the container (it stays, `up -d` restarts it)
#   ./stop-db2.sh --down   db2stop, then remove the container (data stays on the host)
#
# Running `podman-compose stop` alone gives Db2 only a few seconds before it is
# killed, so the next start runs crash recovery. This script avoids that.
set -euo pipefail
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
DOWN=false
case "${1:-}" in
  --down) DOWN=true ;;
  "") ;;
  *) echo "Usage: $0 [--down]" >&2; exit 2 ;;
esac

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

if [[ "$("$ENGINE" inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" == "true" ]]; then
  echo "== Stopping Db2 instance $INST"
  # Disconnect applications, give them a moment, then stop. db2stop force
  # rolls back open units of work; "SQL1032N" just means Db2 was already down.
  "$ENGINE" exec "$C" su - "$INST" -c \
    "db2 force applications all >/dev/null; sleep 5; db2stop force" \
    || echo "db2stop reported an error (see above) - stopping the container anyway"
else
  echo "Container $C is not running - nothing to stop in Db2"
fi

if $DOWN; then
  echo "== Removing container $C"
  "${COMPOSE[@]}" down
else
  echo "== Stopping container $C"
  "${COMPOSE[@]}" stop
fi
