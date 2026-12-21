#!/usr/bin/env bash
# Compare or apply a stored database configuration.
#
#   ./dbcfg.sh check  DB [FILE]   show where database DB differs from FILE
#   ./dbcfg.sh apply  DB [FILE]   set the changeable parameters that differ
#   ./dbcfg.sh create DB [FILE]   create DB with FILE's creation settings
#                                 (territory, code set, collation, page size),
#                                 apply its parameters and run config/<DB>.ddl
#
# FILE defaults to config/<DB>.dbcfg: the unchanged output of
#   db2 get db cfg for <DB>
# e.g. taken from another installation. To refresh it from this container:
#   podman exec db2 su - db2inst1 -c "db2 get db cfg for SAMPLE" > config/SAMPLE.dbcfg
#
# Optional config/<DB>.ddl: SQL statements ending in ";" that create puts into
# the new database (tables etc.), e.g. from another installation:
#   db2look -d <DB> -e -o config/<DB>.ddl
#
# Not applied (environment-specific or set elsewhere): paths (log paths,
# EXTBL_LOCATION, ...), HADR, TSM/vendor and encryption options, and empty
# values. Read-only lines (release level, "pending" states, ...) are ignored.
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

usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[[ $# -ge 2 ]] || usage
CMD=$1; DB=${2^^}; FILE=${3:-config/$DB.dbcfg}
[[ "$CMD" =~ ^(check|apply|create)$ ]] || usage
[[ -f "$FILE" ]] || { echo "Configuration file $FILE not found" >&2; exit 1; }

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then ENGINE=docker
elif command -v podman >/dev/null 2>&1; then ENGINE=podman
else echo "Neither docker nor podman found" >&2; exit 1; fi
db2() { "$ENGINE" exec "$C" su - "$INST" -c "$1"; }
[[ "$("$ENGINE" inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" == "true" ]] \
  || { echo "Container $C is not running - start it with ./start-db2.sh" >&2; exit 1; }

# --- Parsing -------------------------------------------------------------------
# "Description (PARAM) = value"  ->  "PARAM<TAB>value"
params() { sed -nE 's/.*\(([A-Z][A-Z0-9_]*)\) *= ?(.*)$/\1\t\2/p' | sed -E 's/[[:space:]]+$//'; }
# Creation settings have no parameter name: "Database territory   = DE"
creation() {
  sed -nE 's/^ *Database (territory|code set|collating sequence|page size) +=[ ]*(.*)$/\1\t\2/p' \
    | sed -E 's/[[:space:]]+$//'
}
# Comparable form: AUTOMATIC(123) -> AUTOMATIC
norm() { sed -E 's/^AUTOMATIC\(.*\)$/AUTOMATIC/' <<<"$1"; }
# Value for UPDATE DB CFG: AUTOMATIC(123) -> AUTOMATIC, "(MAXAPPLS*8)" -> -1
setval() {
  case "$1" in
    AUTOMATIC*) echo AUTOMATIC ;;
    \(*) echo "-1" ;;
    *) echo "$1" ;;
  esac
}
skip() {
  case "$1" in
    NEWLOGPATH|OVERFLOWLOGPATH|MIRRORLOGPATH|FAILARCHPATH|EXTBL_LOCATION|CTRL_FILE_RECOV_PATH) return 0 ;;
    HADR_*|TSM_*|VENDOROPT|LOGARCHOPT1|LOGARCHOPT2|ENCRLIB|ENCROPTS|SMTP_SERVER) return 0 ;;
  esac
  return 1
}

declare -A want_c have_c want have
while IFS=$'\t' read -r k v; do want_c[$k]=$v; done < <(creation < "$FILE")
while IFS=$'\t' read -r k v; do want[$k]=$v; done < <(params < "$FILE")
[[ ${#want[@]} -gt 0 ]] || { echo "$FILE contains no 'db2 get db cfg' parameters" >&2; exit 1; }

exists() {
  db2 "db2 list db directory" 2>/dev/null \
    | awk '/Database alias/ {print toupper($NF)}' | grep -x "$DB" >/dev/null
}

# --- create --------------------------------------------------------------------
if [[ "$CMD" == create ]]; then
  if exists; then echo "Database $DB already exists" >&2; exit 1; fi
  sql="create database $DB"
  if [[ -n "${want_c[code set]:-}" || -n "${want_c[territory]:-}" ]]; then
    sql+=" using codeset ${want_c[code set]:-UTF-8} territory ${want_c[territory]:-US}"
  fi
  # get db cfg shows the SYSTEM collation of a non-Unicode database as UNIQUE.
  coll=${want_c[collating sequence]:-}
  case "${coll^^}" in UNIQUE) coll=SYSTEM ;; BINARY) coll=IDENTITY ;; esac
  if [[ -n "$coll" ]]; then sql+=" collate using $coll"; fi
  if [[ -n "${want_c[page size]:-}" ]]; then sql+=" pagesize ${want_c[page size]}"; fi
  echo "== $sql"
  db2 "db2 \"$sql\""
  # Same parameters as the file, not CREATE DATABASE's defaults.
  "$0" apply "$DB" "$FILE"
  ddl="config/$DB.ddl"
  if [[ -f "$ddl" ]]; then
    echo "== Running $ddl in $DB"
    # db2 -s: stop at the first failing statement; db2look's own CONNECT TO is fine.
    if "$ENGINE" exec -i "$C" su - "$INST" -c \
         "cat > /tmp/dbcfg-$DB.ddl && db2 connect to $DB >/dev/null && db2 -stvf /tmp/dbcfg-$DB.ddl; rc=\$?; db2 connect reset >/dev/null 2>&1; rm -f /tmp/dbcfg-$DB.ddl; [ \$rc -lt 4 ]" \
         < "$ddl"; then
      echo "== $ddl done"
    else
      echo "== $ddl FAILED - see above. The database exists; fix the file, then drop" >&2
      echo "   the database (db2 drop database $DB) and run create again." >&2
      exit 1
    fi
  fi
  # Grants for the application user on the new database (see README).
  if [[ -x custom/10-db2app-user.sh ]]; then
    "$ENGINE" exec "$C" /var/custom/10-db2app-user.sh | grep -E "$DB:|skipped|empty" || true
  fi
  exit 0
fi

# --- check / apply ---------------------------------------------------------------
exists || { echo "Database $DB does not exist" >&2; exit 1; }
current=$(db2 "db2 get db cfg for $DB")
while IFS=$'\t' read -r k v; do have_c[$k]=$v; done < <(creation <<<"$current")
while IFS=$'\t' read -r k v; do have[$k]=$v; done < <(params <<<"$current")

echo "== Creation settings of $DB (fixed; only a new database can change them)"
fixed_diff=0
for k in territory "code set" "collating sequence" "page size"; do
  w=${want_c[$k]:-}; h=${have_c[$k]:-}
  if [[ -z "$w" ]]; then continue; fi
  if [[ "${w^^}" == "${h^^}" ]]; then printf '   %-20s %s\n' "$k" "$h"
  else printf '   %-20s %s  (file: %s)  DIFFERENT\n' "$k" "$h" "$w"; fixed_diff=1; fi
done

echo "== Parameters that differ from $FILE"
declare -a todo=()
skipped=0
for k in $(printf '%s\n' "${!want[@]}" | sort); do
  w=${want[$k]}
  # "NOT APPLICABLE": e.g. NCHAR_MAPPING of a non-Unicode database.
  if [[ -z "$w" || "$w" == "NOT APPLICABLE" ]] || skip "$k"; then skipped=$((skipped+1)); continue; fi
  if [[ -z "${have[$k]+x}" ]]; then
    printf '   %-22s not known to this Db2 level - skipped\n' "$k"; continue
  fi
  h=${have[$k]}
  if [[ "$(norm "$w")" != "$(norm "$h")" ]]; then
    printf '   %-22s %-22s -> %s\n' "$k" "$h" "$w"
    todo+=("$k")
  fi
done
if [[ ${#todo[@]} -eq 0 ]]; then echo "   none"; fi
echo "   ($skipped environment-specific or empty parameters not compared)"

if [[ "$CMD" == check ]]; then
  if [[ $fixed_diff -eq 1 || ${#todo[@]} -gt 0 ]]; then exit 3; fi
  exit 0
fi

# --- apply -----------------------------------------------------------------------
if [[ ${#todo[@]} -gt 0 ]]; then
  echo "== Applying ${#todo[@]} parameter(s) to $DB"
  failed=0; deferred=0
  for k in "${todo[@]}"; do
    v=$(setval "${want[$k]}")
    out=$(db2 "db2 update db cfg for $DB using $k $v" 2>&1) && rc=0 || rc=$?
    if [[ $rc -ge 4 ]]; then
      echo "   $k: FAILED"; sed 's/^/      /' <<<"$out"; failed=$((failed+1))
    else
      echo "   $k = $v"
      if grep SQL1363W <<<"$out" >/dev/null; then deferred=1; fi
    fi
  done
  if [[ $deferred -eq 1 ]]; then
    echo "== Some changes need the database to be reactivated"
    if db2 "db2 deactivate db $DB && db2 activate db $DB" >/dev/null 2>&1; then
      echo "   $DB reactivated - all changes are in effect"
    else
      echo "   Could not reactivate (applications connected?). The changes take effect"
      echo "   after: db2 deactivate db $DB; db2 activate db $DB"
    fi
  fi
  if [[ $failed -gt 0 ]]; then echo "== $failed parameter(s) could not be set - see above"; fi
fi
if [[ $fixed_diff -eq 1 ]]; then
  echo "== The creation settings above differ. Only a new database can fix that:"
  echo "   drop it, then ./dbcfg.sh create $DB $FILE (and reload its data)."
fi
