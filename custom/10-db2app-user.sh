#!/bin/bash
# Create the application user (default: db2app -> Db2 authorization ID DB2APP)
# inside the container and grant it rights on every local database.
#
# Why on every start: Db2 authenticates against the container's OS users, and
# /etc/passwd is not on the persistent volume - every new container (update,
# `down`/`up`) starts without this user. The Db2 grants themselves are stored in
# the databases and survive; re-granting is harmless.
#
# Runs as root inside the container. It is started
#   - by IBM's setup, which runs scripts in /var/custom after Db2 is up, and
#   - by start-db2.sh / update-db2.sh once Db2 is ready (safety net, and to
#     cover databases created after the container started).
# Running it again at any time is safe:
#   podman exec db2 /var/custom/10-db2app-user.sh
#
# Settings (from .env via docker-compose.yml):
#   DB2APP_USER      OS user / Db2 authorization ID (default db2app)
#   DB2APP_PASSWORD  its password; empty = do nothing
#   DB2APP_GRANTS    database authorities to grant on every local database

APP_USER=${DB2APP_USER:-db2app}
APP_USER=${APP_USER,,}          # Linux user names are lower case; Db2 upper-cases the ID
INST=${DB2INSTANCE:-db2inst1}
GRANTS=${DB2APP_GRANTS:-DBADM WITH DATAACCESS WITH ACCESSCTRL}

log() { echo "(*) [db2app-user] $*"; }

if [[ $(id -u) -ne 0 ]]; then
  log "must run as root - skipped"; exit 0
fi
if [[ -z "${DB2APP_PASSWORD:-}" ]]; then
  log "DB2APP_PASSWORD is empty - no application user created"; exit 0
fi
if [[ "$APP_USER" == "${INST,,}" ]]; then
  log "DB2APP_USER must differ from the instance owner ($INST) - skipped"; exit 0
fi
if [[ ! "$APP_USER" =~ ^[a-z][a-z0-9_]{0,7}$ ]]; then
  log "invalid DB2APP_USER '$APP_USER' (1-8 chars: letters, digits, _) - skipped"; exit 0
fi

# --- OS user -----------------------------------------------------------------
if id "$APP_USER" >/dev/null 2>&1; then
  log "OS user $APP_USER exists"
else
  useradd -m -s /bin/bash "$APP_USER" && log "OS user $APP_USER created"
fi
echo "$APP_USER:$DB2APP_PASSWORD" | chpasswd && log "password of $APP_USER set"

# Db2 command line for the new user (db2 / db2 connect / clpplus from a shell).
profile="/home/$APP_USER/.bashrc"
inst_home=$(getent passwd "$INST" | cut -d: -f6)
if [[ -n "$inst_home" && -f "$inst_home/sqllib/db2profile" ]] \
   && ! grep "sqllib/db2profile" "$profile" >/dev/null 2>&1; then
  echo ". $inst_home/sqllib/db2profile" >> "$profile"
fi

# --- Db2 grants ----------------------------------------------------------------
# The instance owner created the databases, so it holds SECADM/ACCESSCTRL and
# may grant all of these, including DATAACCESS.
dbs=$(su - "$INST" -c "db2 list db directory" 2>/dev/null | awk '
  /Database alias/ {a=$NF}
  /Directory entry type/ && $NF=="Indirect" {print a}')
if [[ -z "$dbs" ]]; then
  log "no local databases found - no grants"
fi
# db2 CLP exit codes: 0 ok, 1 no rows, 2 warning (e.g. already granted), 4+ error.
for d in $dbs; do
  if su - "$INST" -c "db2 -v connect to $d >/dev/null && db2 -v \"grant $GRANTS on database to user ${APP_USER^^}\"; rc=\$?; db2 connect reset >/dev/null; [ \$rc -lt 4 ]" >/tmp/db2app-grant.log 2>&1; then
    log "$d: granted $GRANTS to ${APP_USER^^}"
  else
    log "$d: grant failed:"; sed 's/^/    /' /tmp/db2app-grant.log
  fi
done
exit 0
