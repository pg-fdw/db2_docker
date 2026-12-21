# IBM Db2 LUW in a container

This setup runs IBM Db2 LUW from IBM's official image (`icr.io/db2_community/db2:latest`).
The instance and all of its databases live in a folder on the host, so the container can be
thrown away at any time. To update Db2, you pull IBM's newest image and recreate the
container. The new container picks up the same instance and databases and brings them up
to the new code level.

> **One container runs one Db2 instance.** For a second instance, use a copy of this folder
> with its own container. See [One container per instance](#one-container-per-instance).

- [How it works](#how-it-works)
- [One container per instance](#one-container-per-instance)
- [Files](#files)
- [Prerequisites](#prerequisites)
- [Configuration](#configuration)
- [First start](#first-start)
- [Daily operation](#daily-operation)
- [Connecting](#connecting)
- [Application user (DB2APP)](#application-user-db2app)
- [Custom startup scripts (custom/)](#custom-startup-scripts-custom)
- [Upgrading Db2](#upgrading-db2)
- [Backup and restore](#backup-and-restore)
- [Changing configuration later](#changing-configuration-later)
- [Database configuration files (dbcfg.sh)](#database-configuration-files-dbcfgsh)
- [Starting automatically at boot](#starting-automatically-at-boot)
- [Moving or removing everything](#moving-or-removing-everything)
- [Deploying on Synology (Container Manager)](#deploying-on-synology-container-manager)
- [Troubleshooting](#troubleshooting)

## How it works

```
host                                     container "db2" (disposable)
───────────────────────────────          ────────────────────────────────
$DB2_DATA_DIR    ───────────────────▶    /database   instance home, sqllib,
                                                     databases, logs, db2 config
$DB2_BACKUP_DIR  ───────────────────▶    /backup     backup images
localhost:$DB2_PORT ────────────────▶    :50000      Db2 TCP/IP listener
```

- The container keeps no state of its own. Everything Db2 writes ends up under `/database`,
  including the instance owner's home directory (`PERSISTENT_HOME=true`).
- `UPDATEAVAIL=YES` tells IBM's startup script that it may find an existing instance under
  `/database` that comes from an older image. In that case it updates the instance
  (`db2iupdt` for a fix pack, `db2iupgrade` for a new release) before starting Db2.
- `pull_policy: always` makes every `up` check the registry for a newer `latest`.
- The hostname is fixed (`DB2_HOSTNAME`) because Db2 stores it in `sqllib/db2nodes.cfg` on
  the data folder. If the hostname changed with every new container, the instance would not
  start.

## One container per instance

> **Rule:** each container runs exactly one Db2 instance, the one named by
> `DB2_INSTANCE_NAME` in `.env`. Don't create more instances inside it with `db2icrt`. For
> another instance, run another container from a copy of this folder.

### Why

- **Updates only cover one instance.** On every new container, IBM's startup script
  (`UPDATEAVAIL=YES`) updates only the instance named in `DB2INSTANCE`. A second instance
  created by hand is not updated. Its OS user isn't recreated in the new container either,
  because only the data folder survives a recreate. After the next `update-db2.sh` that
  instance won't start, or will run on code it no longer matches.
- **IBM built the image this way.** The startup script, the health check and all scripts here
  assume one instance per container.
- **Instances stay independent.** You can stop, update, back up or roll back one instance
  without touching any other. You can pin one to a fixed image tag while another follows
  `latest`, and give each its own memory, port and folders.

### First check whether a new database is enough

A second instance mainly costs memory, because each one runs its own Db2 engine. To keep
data apart, a second database in the existing instance is usually enough:

```bash
podman exec db2 su - db2inst1 -c "db2 create database NEWDB"
```

`update-db2.sh` finds and updates all local databases of the instance automatically.

You need a separate instance (and therefore a separate container) when you want:

- a different Db2 version, or a different update schedule
- different instance-wide settings (`dbm cfg`, `db2set` registry variables, BLU, Oracle
  compatibility)
- separate users or permissions at the instance level
- to restart or update one without affecting the other

### Adding another instance

Use one **folder per instance**, each a copy of this one:

```
db2_docker/        container db2,      port 50000, data/   (this folder)
db2_docker_test/   container db2test,  port 50001, data/   (copy)
```

1. Copy the folder without its data or backups:
   ```bash
   mkdir ../db2_docker_test
   cp -a docker-compose.yml .env *.sh README.md custom config ../db2_docker_test/
   ```
2. In the copy's `.env`, change every value that has to be unique on this host:

   | Variable | Example for the copy |
   |---|---|
   | `DB2_CONTAINER_NAME` | `db2test` |
   | `DB2_HOSTNAME` | `db2test` |
   | `DB2_PORT` | `50001` |
   | `DB2_DATA_DIR` | `/home/temuenz/db2_docker_test/data` |
   | `DB2_BACKUP_DIR` | `/home/temuenz/db2_docker_test/backup` |

   `DB2_INSTANCE_NAME`, the password and the database settings can be the same or
   different. Each container has its own users.
3. In the copy, run `./start-db2.sh`. Its first start creates the new instance.

All scripts read their settings from the `.env` in their own folder, so every copy is managed
on its own. Run `./start-db2.sh`, `./stop-db2.sh` or `./update-db2.sh` in the folder of the
instance you mean.
The copies share the image, so it takes disk space only once.

**Don't put several Db2 services into one `docker-compose.yml`.** podman-compose puts all
services of one compose file into a single Podman pod. Containers in a pod share one network,
so two Db2 containers would both try to use port 50000 and collide. Separate folders are
separate compose projects, and each gets its own pod.

**Never point two containers at the same data folder.** Db2 would run the same instance twice
on the same files and damage the databases. The `:Z` SELinux label also allows only one
container to use the folder.

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | Service definition. You normally don't need to edit it. |
| `.env` | All settings: image, folders, port, instance, passwords. Only the owner can read it, because it holds the passwords. **Not in git** (listed in `.gitignore`). |
| `.env.example` | Template for `.env`, without passwords or local paths. In git. When you add a setting to `.env`, add it here too. |
| `update-db2.sh` | Updates Db2 to the newest image, optionally taking a backup first. |
| `start-db2.sh` | Starts Db2 and waits until it is ready. The first start creates the instance. `--sample` adds IBM's SAMPLE database. |
| `stop-db2.sh` | Stops Db2 cleanly (`db2stop`), then stops or removes the container. |
| `custom/10-db2app-user.sh` | Creates the application user `db2app` and grants it rights on every start. See [Application user](#application-user-db2app). |
| `custom/99-done.sh` | Marks the end of the custom scripts. See [Custom startup scripts](#custom-startup-scripts-custom). |
| `dbcfg.sh` | Compares a database with a stored configuration, applies it, or creates a database with its creation settings. See [Database configuration files](#database-configuration-files-dbcfgsh). |
| `config/*.dbcfg`, `config/*.ddl` | Stored database configurations (`db2 get db cfg` output), and optional SQL that creates a database's tables. `SAMPLE.dbcfg` and `SAMPLE1.dbcfg` come from the installation outside the container. |
| `data/` | Default `DB2_DATA_DIR`: the instance and its databases. **Never delete this folder unless you mean to.** |
| `backup/` | Default `DB2_BACKUP_DIR`: backup images. |

## Prerequisites

- Podman with `podman-compose`, or Docker with `docker compose` or `docker-compose`. The
  commands below use `podman` and `podman-compose`. With Docker, use `docker` and
  `docker compose` instead. For a Synology NAS, see
  [Deploying on Synology](#deploying-on-synology-container-manager).
- About 4 GB of disk space for the image, plus whatever your databases need.
- At least 2 GB of RAM for Db2; 4 GB or more is better.
- Access to `icr.io`, IBM's container registry. You don't need to log in.

**Rootless or root.** On this host, Podman runs without root (rootless). Db2 normally works that way
because the container runs `privileged`. If the first start fails while Db2 sets its kernel
IPC parameters, run everything as root instead (`sudo podman-compose ...`). Pick one mode and
stick with it: the files in the data folder are owned by whichever user created them, and
the other mode cannot use them.

**SELinux.** The folder mounts use `:Z`, which relabels the host folders so the container can
use them. That label is private to this container, so don't mount the same folders into a
second container.

## Configuration

All settings are in [.env](.env). Compose reads it automatically. Settings exported in your
shell take precedence over `.env`.

| Variable | Default | Meaning | Takes effect |
|---|---|---|---|
| `DB2_IMAGE` | `icr.io/db2_community/db2:latest` | Image to run. Pin a tag such as `…/db2:12.1.3.0` to control when updates happen. | next recreate |
| `DB2_CONTAINER_NAME` | `db2` | Container name, used by all the commands below. | next recreate |
| `DB2_HOSTNAME` | `db2server` | Hostname inside the container. **Don't change this after the first start** (see [Troubleshooting](#troubleshooting)). | next recreate |
| `DB2_DATA_DIR` | `./data` (absolute path) | Host folder for the instance and its databases. It must exist. | next recreate |
| `DB2_BACKUP_DIR` | `./backup` (absolute path) | Host folder mounted at `/backup`. | next recreate |
| `DB2_PORT` | `50000` | Host port that maps to Db2's port 50000. | next recreate |
| `DB2_SHM_SIZE` | `2g` | Size of `/dev/shm` in the container. | next recreate |
| `DB2_INSTANCE_NAME` | `db2inst1` | Name of the instance and of its owner. | first start only |
| `DB2INST1_PASSWORD` | – (required) | Password of the instance owner. | every recreate |
| `BLU` | `false` | Configure the instance for BLU Acceleration (column-organized tables). | first start only |
| `ENABLE_ORACLE_COMPATIBILITY` | `false` | Turn on Oracle compatibility mode for new databases. | first start only |
| `DB2APP_USER` | `db2app` | Application user, besides the instance owner. | every recreate |
| `DB2APP_PASSWORD` | – (required) | Its password. | every recreate |
| `DB2APP_GRANTS` | `DBADM WITH DATAACCESS WITH ACCESSCTRL` (set in `docker-compose.yml`) | Authorities it gets on every local database. Set it in `.env` to override. | every recreate |

Notes:

- "Next recreate" means the setting applies when the container is recreated:
  `./stop-db2.sh --down && ./start-db2.sh`. Restarting the container alone does not apply it.
- "First start only" means the setting is used when the instance or database is created.
  After that the instance lives in the data folder and ignores the setting. See
  [Changing configuration later](#changing-configuration-later).
- The instance setting is named `DB2_INSTANCE_NAME` on purpose. A Db2 client installed on the
  host usually exports `DB2INSTANCE`, which would override `.env`.
- Several values are fixed in `docker-compose.yml` because the update mechanism depends on
  them: `UPDATEAVAIL=YES`, `PERSISTENT_HOME=true`, `LICENSE=accept`, `HADR_ENABLED=false`.

## First start

The first time the container starts on an empty data folder, IBM's image creates the instance.
It creates **no databases**: you create those explicitly afterwards, with the scripts.

1. Create `.env` from the template. It isn't in git because it holds passwords:
   ```bash
   cp .env.example .env && chmod 600 .env
   ```
2. Edit `.env`:
   - Set the passwords: `DB2INST1_PASSWORD` (required) and `DB2APP_PASSWORD` (for the
     [application user](#application-user-db2app)).
   - Set `DB2_DATA_DIR` and `DB2_BACKUP_DIR` to absolute paths, for example
     `/home/<you>/db2_docker/data`.
   - Choose what the instance should look like. These values are used **only on this first
     start**:
     - `DB2_INSTANCE_NAME`
     - `BLU`
     - `ENABLE_ORACLE_COMPATIBILITY`
3. Start it:
   ```bash
   ./start-db2.sh
   ```
   This takes several minutes, mostly for the image download. In a second terminal,
   `podman logs -f db2` shows what IBM's startup script is doing.
4. Create the databases you need:
   ```bash
   ./start-db2.sh --sample          # IBM's SAMPLE database, configured like config/SAMPLE.dbcfg
   ./dbcfg.sh create SAMPLE1        # SAMPLE1 from config/SAMPLE1.dbcfg
   ```
   Any other database: `podman exec db2 su - db2inst1 -c "db2 create database MYDB"`. The
   application user gets its rights on databases created by the scripts straight away, and on
   others at the next start (see [Application user](#application-user-db2app)).

To change a first-start value afterwards, see
[Changing configuration later](#changing-configuration-later).

### What `start-db2.sh` does

You use the same script for the first start and every later start:

1. Creates `DB2_DATA_DIR` and `DB2_BACKUP_DIR` if they don't exist. Warns if the password in
   `.env` is weak (the example value, or the same as the user name).
2. If the container isn't running, starts it with `podman-compose up -d` and waits until Db2
   is up and the [custom scripts](#custom-startup-scripts-custom) have finished. If the data folder is empty, it says this is the first start that
   creates the instance. If the container is already running, it skips this step.
3. With `--sample`: runs IBM's `db2sampl` as the instance owner, unless a database with that
   name already exists. If `config/<NAME>.dbcfg` or `config/SAMPLE.dbcfg` exists, it creates
   the database with that file's territory and applies its parameters (see
   [Database configuration files](#database-configuration-files-dbcfgsh)). Then it counts
   the rows in EMPLOYEE as a check.
4. Lists the databases of the instance and reports that Db2 is ready.

| Option | Effect |
|---|---|
| *(none)* | Start Db2 and wait until it is ready. |
| `--sample` | Also create IBM's `SAMPLE` database if it doesn't exist. |
| `--sample NAME` | The same, with another name (1–8 characters), for example `--sample SAMPLE2`. |

IBM's `SAMPLE` database holds the tables, views and XML data (EMPLOYEE, DEPARTMENT, PROJECT,
…) that IBM's documentation uses in its examples. `--sample` creates it like the SAMPLE in
`config/SAMPLE.dbcfg`, and `--sample NAME` creates further copies under other names.

The script never creates a second instance. For another instance, see
[One container per instance](#one-container-per-instance).

### Starting by hand

The script is optional. `podman-compose up -d` does the same start. Wait for
`(*) Custom scripts completed.` in `podman logs -f db2`. A sample database can be added at any
time with:

```bash
podman exec db2 su - db2inst1 -c "db2sampl -name SAMPLE"
```

## Daily operation

Replace `db2` and `db2inst1` if you changed `DB2_CONTAINER_NAME` or `DB2_INSTANCE_NAME`.

| Task | Command |
|---|---|
| Start | `./start-db2.sh` |
| Apply `.env` changes | `./stop-db2.sh --down && ./start-db2.sh` |
| Status | `podman ps --filter name=db2` (the health column shows whether Db2 itself is up) |
| Log of the startup script | `podman logs -f db2` |
| Db2 diagnostic log | `podman exec db2 su - db2inst1 -c "tail -f sqllib/db2dump/DIAG0000/db2diag.log"` |
| Shell as the instance owner | `podman exec -it db2 su - db2inst1` |
| One Db2 command | `podman exec db2 su - db2inst1 -c "db2 list active databases"` |
| Stop | `./stop-db2.sh` |
| Restart | `./stop-db2.sh && ./start-db2.sh` |
| Remove the container (data stays) | `./stop-db2.sh --down` |

### Stopping cleanly

`podman-compose stop` gives the container only a few seconds before it kills it. Db2 then
runs crash recovery on its next start. Use `stop-db2.sh` instead:

```bash
./stop-db2.sh          # stop Db2, then stop the container; ./start-db2.sh starts it again
./stop-db2.sh --down   # stop Db2, then remove the container; the data folder is untouched
```

The script disconnects all applications, runs `db2stop force` as the instance owner (open
transactions are rolled back), and then stops or removes the container. If the container
isn't running, it skips the Db2 step. It reads the container and instance names from `.env`.

Use it before host maintenance, before copying the data folder, and whenever you would
otherwise run `podman-compose stop` or `down`.

## Connecting

From other machines, connect to `<host>:$DB2_PORT`. Use the application user `db2app` (see
[Application user](#application-user-db2app)) for applications and daily work, and
`db2inst1` with `DB2INST1_PASSWORD` for administration. If the host has a firewall, open the port, for example
`sudo firewall-cmd --add-port=50000/tcp --permanent && sudo firewall-cmd --reload`.

**JDBC**

```
jdbc:db2://<host>:50000/SAMPLE:user=db2app;password=<password>;
```

**Db2 client or CLP on the host** (for example the `sqllib` in your home directory):

```bash
db2 catalog tcpip node DB2CTR remote localhost server 50000
db2 catalog database SAMPLE as CTRTEST at node DB2CTR
db2 terminate
db2 connect to CTRTEST user db2app
```

Use an alias (`CTRTEST` here) that doesn't clash with databases of your local instance.

## Application user (DB2APP)

Besides the instance owner `db2inst1`, the container has a second user, `db2app` (Db2
authorization ID `DB2APP`), for applications and daily work with the databases.

This container is meant as a **development and test backend**, so by default `db2app` gets
**DBADM with DATAACCESS and ACCESSCTRL** on every database: it can do anything within a database, including creating and
dropping any objects, reading and changing all data, granting rights to others, and running
RUNSTATS, REORG, LOAD and similar utilities. It can't administer the instance: it can't stop
Db2, change instance settings (`dbm cfg`), create or drop databases, or take backups. Keep
`db2inst1` for that.

### Setting it up

Set a password in `.env`. `DB2APP_PASSWORD` is required: compose refuses to start without it.

```ini
DB2APP_USER=db2app
DB2APP_PASSWORD=<password>
```

The rights come from `DB2APP_GRANTS`. Its default, `DBADM WITH DATAACCESS WITH ACCESSCTRL`, is
set in `docker-compose.yml`.
To give fewer rights, set `DB2APP_GRANTS` in `.env`; that overrides the default (see below).

Then start, or recreate the container: `./stop-db2.sh --down && ./start-db2.sh`.

### How it works

Db2 checks passwords against the OS users **inside the container**, and these are lost with
every new container: only `/database` is kept. So
[custom/10-db2app-user.sh](custom/10-db2app-user.sh) creates the user again on every start:

1. It creates the OS user, if it's missing, and sets its password from `.env`.
2. On every local database, it grants the authorities from `DB2APP_GRANTS`, as the
   instance owner. The grants are stored in the databases themselves, so granting them again
   changes nothing.

Two things run the script, and running it twice does no harm:

- **IBM's setup** runs every script in `/var/custom` (the `custom/` folder here) once Db2 is
  up (see [Custom startup scripts](#custom-startup-scripts-custom)). That covers starts that
  don't go through the scripts, such as a restart after a crash or after a reboot.
- **`start-db2.sh` and `update-db2.sh`** run it again once Db2 is ready and IBM's run has
  finished. That also covers
  databases created since the container started, and the update script only runs it after
  the databases are upgraded.

A database created later (`db2 create database`, `db2sampl`) gets the grants on the next
start. To grant them right away:

```bash
podman exec db2 /var/custom/10-db2app-user.sh
```

### What the grants allow

The default is `DBADM WITH DATAACCESS WITH ACCESSCTRL`, which covers every authority below:

- `DBADM`: create, change and drop any object, run utilities such as RUNSTATS, REORG and LOAD.
- `DATAACCESS`: read and change the data in all tables, including other users' tables.
- `ACCESSCTRL`: grant and revoke rights on the database's objects.

**The options matter.** In Db2 12.1 a plain `GRANT DBADM` gives neither `DATAACCESS` nor
`ACCESSCTRL`. In a test, `db2app` with plain DBADM could create tables but got `SQL0551N` when
it read a table that `db2inst1` had created.

For a setup closer to production, where the application user may only work with data, set
for example this in `.env`:

```ini
DB2APP_GRANTS=CONNECT, CREATETAB, BINDADD, IMPLICIT_SCHEMA, DATAACCESS
```

| Authority | Allows |
|---|---|
| `DBADM` | Administering everything within the database. Doesn't include `DATAACCESS` or `ACCESSCTRL` unless granted `WITH DATAACCESS WITH ACCESSCTRL` (the default here). |
| `ACCESSCTRL` | Granting and revoking rights on the database's objects. |
| `CONNECT` | Connecting to the database. |
| `CREATETAB` | Creating tables. |
| `BINDADD` | Creating packages, which embedded SQL, stored procedures and some drivers need. |
| `IMPLICIT_SCHEMA` | Creating objects in a new schema, which is created on the fly. |
| `DATAACCESS` | Reading and changing the data in **all** tables and views of the database, and running all packages and routines. |

For even tighter control, also leave out `DATAACCESS` and grant table rights one by one as
`db2inst1`, for example `grant select, insert, update, delete on ns.orders to user DB2APP`.

**Narrowing the rights doesn't take any away.** Grants are stored in the databases, and the
script only adds. If `db2app` already has these rights, revoke them on each database as
`db2inst1`: `revoke dbadm on database from user DB2APP`, and likewise `dataaccess` and
`accessctrl`. Each one is revoked separately.

### Using it

```bash
# Shell inside the container as db2app, with the db2 command line ready to use
podman exec -it db2 su - db2app
db2 connect to SAMPLE

# From outside the container, see Connecting
jdbc:db2://<host>:50000/SAMPLE:user=db2app;password=<password>;
```

Tables that `db2app` creates without naming a schema go into the schema `DB2APP`.

### Changing or removing it

| Task | How |
|---|---|
| Change the password | Set `DB2APP_PASSWORD` in `.env`, then `./stop-db2.sh --down && ./start-db2.sh`. |
| Rename the user | Set `DB2APP_USER` and recreate the container. Grants for the old name stay in the databases; revoke them by hand. |
| No application user | Remove the `:?…` from `DB2APP_PASSWORD` in `docker-compose.yml`, leave it empty in `.env` and recreate. The script then creates no user. Grants for `DB2APP` stay in the databases until you revoke them. |

## Custom startup scripts (custom/)

The `custom/` folder is mounted at `/var/custom`. After every start of a container, once Db2
is up, IBM's setup runs the scripts in it. It does this on creation and on every restart,
for example after a crash or a reboot. That's how `10-db2app-user.sh` sets up the
application user.

| Script | Purpose |
|---|---|
| `10-db2app-user.sh` | Creates the [application user](#application-user-db2app) and grants it rights. |
| `99-done.sh` | Prints `(*) Custom scripts completed.`. The scripts wait for this line (see below). **Keep it the last name in sort order.** |

### Order and rules

IBM's setup (`/var/db2_setup/lib/setup_db2_instance.sh` in the image) runs them like this:

```bash
for script in `ls /var/custom`; do
   echo "(*) Running $script ..."
   /var/custom/$script
done
```

This leads to the following rules:

- **The order is the sort order of the file names.** The container has no language setting,
  so `ls` sorts by byte value: digits first, then uppercase letters, `_`, then lowercase
  letters. The sort is lexical, not numeric: `10-b` comes before `2-a`. Use prefixes of the
  same length: `10-`, `20-`, … `90-`.
- **One after the other.** Each script starts only after the previous one has finished.
- **A failing script doesn't stop the rest.** Exit codes are ignored. A script that depends
  on an earlier one has to check for itself that what it needs is there.
- **Every file in the folder is run,** including a README, editor backup files (`foo.sh~`)
  and files without execute permission (those fail with "Permission denied"). Keep only
  executable scripts in `custom/`, with no spaces in their names.
- **They run as root and on every start,** so each one must be safe to run again. Run Db2
  commands as the instance owner: `su - "$DB2INSTANCE" -c "db2 …"`.
- **They see only the container's environment,** that is, the variables listed under
  `environment:` in `docker-compose.yml`. A new variable in `.env` has to be added there too,
  and changes reach the scripts only when the container is recreated.

### Waiting for the scripts

IBM prints `(*) Setup has completed.` *before* it runs the custom scripts. So
`start-db2.sh` and `update-db2.sh` wait for the line from `99-done.sh` instead. Everything
they do afterwards (`--sample`, `dbcfg.sh`, database upgrades) happens only after all custom
scripts have finished. When you start the container by hand, wait for the same line:

```bash
podman logs -f db2 | grep -m1 "Custom scripts completed"
```

If `99-done.sh` is missing, the scripts fall back to waiting for `Setup has completed`.

### Adding a script

```bash
cat > custom/20-mysetup.sh <<'EOF'
#!/bin/bash
echo "(*) [mysetup] ..."
su - "$DB2INSTANCE" -c "db2 connect to SAMPLE && db2 \"...\"; db2 connect reset"
exit 0
EOF
chmod +x custom/20-mysetup.sh
```

It runs from the next start of the container. To run it now:
`podman exec db2 /var/custom/20-mysetup.sh`.

## Upgrading Db2

### Recommended: `update-db2.sh`

```bash
./update-db2.sh --backup     # with an offline backup of every database first (recommended)
./update-db2.sh              # without a backup
```

The script does the following:

1. With `--backup`: quiesces and deactivates each local database, then backs it up
   (compressed) to `DB2_BACKUP_DIR`. Applications are disconnected during the backup.
2. Pulls `DB2_IMAGE`. If the running container already uses the newest image, it stops here
   without changing anything.
3. Stops Db2 cleanly and removes the old container (by running `stop-db2.sh --down`), then
   starts a new container from the new image.
4. Waits until Db2 is up and the custom scripts have finished. During this time IBM's
   startup script updates the instance to the new level (`UPDATEAVAIL=YES`).
5. For each local database:
   - If the database comes from an older major release (Db2 reports `SQL5035N`), it runs
     `UPGRADE DATABASE`.
   - It then runs `db2updvNN` (for example `db2updv121`) to apply the fix pack's catalog
     updates. This is safe to repeat.
6. Prints the new `db2level` and removes images that are no longer used.

Expect downtime from step 3 until the script finishes, usually a few minutes.

### Manual upgrade

These are the same steps as the script, for when you want to watch each one:

```bash
podman exec db2 su - db2inst1 -c "db2 backup db SAMPLE to /backup compress"   # needs no connections
podman pull icr.io/db2_community/db2:latest
./stop-db2.sh --down
podman-compose up -d
podman logs -f db2                                                           # wait for "Custom scripts completed"
podman exec db2 su - db2inst1 -c "db2level"
podman exec db2 su - db2inst1 -c "db2updv121 -d SAMPLE"                     # match the version shown by db2level
```

After a jump to a new major release (for example 11.5 → 12.1), run
`db2 upgrade database SAMPLE` before `db2updvNN`.

### Before you upgrade

- **There is no way back.** An instance and its databases that were updated to a newer level
  won't start on an older image. To go back you need a backup and a data folder from before
  the upgrade (see below).
- **Major releases** (11.5 → 12.1) change the instance and the databases more deeply than fix
  packs. Read IBM's upgrade notes first and always use `--backup`. If you want to decide
  yourself when a major release arrives, pin a tag in `DB2_IMAGE` instead of `latest`.
- **Highest safety:** besides the database backup, copy the whole data folder while Db2 is
  stopped:
  ```bash
  ./stop-db2.sh
  podman unshare cp -a data data.before-upgrade      # rootless; as root use plain cp -a
  ```
  `podman unshare` is needed because in rootless mode the files belong to user IDs that are
  mapped from inside the container.

### Going back after a failed upgrade

1. `./stop-db2.sh --down`
2. Replace the data folder with the copy from before the upgrade
   (`podman unshare rm -rf data && podman unshare mv data.before-upgrade data`).
3. Set `DB2_IMAGE` in `.env` to the tag you ran before. The update script prints the old
   level, and `podman images` lists the images still present.
4. `./start-db2.sh`

Without a copy of the data folder: start a fresh instance on the old image with an empty data
folder, then restore the backup images. See [Backup and restore](#backup-and-restore).

## Backup and restore

Backups are written to `/backup` in the container, which is `DB2_BACKUP_DIR` on the host.

```bash
# Offline backup: needs exclusive access, disconnects nobody by itself
podman exec db2 su - db2inst1 -c "db2 deactivate db SAMPLE; db2 backup db SAMPLE to /backup compress"

# List backup images
ls -l backup/

# Restore (overwrites the existing database; the timestamp is part of the file name)
podman exec db2 su - db2inst1 -c "db2 restore db SAMPLE from /backup taken at 20261217093000 replace existing without prompting"
```

Online backups, taken while applications stay connected, need archive logging. You enable it
once per database. The following command puts the database in backup-pending state, so take
one offline backup right after it:

```bash
podman exec db2 su - db2inst1 -c "mkdir -p /database/archlogs && db2 update db cfg for SAMPLE using LOGARCHMETH1 DISK:/database/archlogs"
```

After that, `db2 backup db SAMPLE online to /backup compress include logs` works while the
database is in use.

## Changing configuration later

Settings marked "first start only" in the table above have no effect once the instance
exists. Change these things inside Db2 instead. The changes are stored in the data folder and
survive upgrades.

| What | How |
|---|---|
| Instance settings | `db2 update dbm cfg using <param> <value>`, then `db2stop; db2start` |
| Database settings | `db2 update db cfg for SAMPLE using <param> <value>`, or all at once from a stored file with `./dbcfg.sh apply` (see [Database configuration files](#database-configuration-files-dbcfgsh)) |
| Registry variables | `db2set <VAR>=<value>`, then `db2stop; db2start` |
| More databases | `db2 create database NEWDB` (run as `db2inst1`). The update script finds all local databases automatically. |
| Password | Change `DB2INST1_PASSWORD` in `.env`, then `./stop-db2.sh --down && ./start-db2.sh`. The instance owner's OS account is created anew in every new container. |

To use a different instance name, BLU, or Oracle compatibility for the whole instance, start
from an empty data folder. Move existing databases over with backup and restore, or with
`db2move`.

## Database configuration files (dbcfg.sh)

You can store the configuration of a database in the repository as a file and apply it to a
database in the container. That way a database here can be set up like one from another
installation. The repository holds two, both from the installation outside the container:

| File | Database | How to create it here |
|---|---|---|
| [config/SAMPLE.dbcfg](config/SAMPLE.dbcfg) | IBM's sample database: DE, UTF-8, 8 KB pages | `./start-db2.sh --sample` |
| [config/SAMPLE1.dbcfg](config/SAMPLE1.dbcfg) | Empty database with the table DATAXML: CH, ISO-8859-15, 4 KB pages | `./dbcfg.sh create SAMPLE1` |

### The file

A `.dbcfg` file is the unchanged output of `db2 get db cfg`. You can take it from any Db2
installation:

```bash
db2 get db cfg for SAMPLE > config/SAMPLE.dbcfg                                     # another installation
podman exec db2 su - db2inst1 -c "db2 get db cfg for SAMPLE" > config/SAMPLE.dbcfg   # this container
```

The file is named after the database it is for: `config/<DB>.dbcfg`.

Next to it, an optional `config/<DB>.ddl` holds SQL statements, each ending in `;`, that
`create` runs in the new database, for example to create its tables. `db2look` writes such a
file from an existing database:

```bash
db2look -d SAMPLE1 -e -o config/SAMPLE1.ddl      # on the installation the database comes from
```

Check the file before using it: it may refer to tablespaces, bufferpools or users that don't
exist in the container.

### Commands

```bash
./dbcfg.sh check  SAMPLE      # show where SAMPLE differs from config/SAMPLE.dbcfg
./dbcfg.sh apply  SAMPLE      # set the parameters that differ
./dbcfg.sh create SAMPLE1     # create SAMPLE1 from config/SAMPLE1.dbcfg (and config/SAMPLE1.ddl)
./dbcfg.sh create MYDB config/SAMPLE1.dbcfg   # another database with SAMPLE1's settings
```

The file name is optional and defaults to `config/<DB>.dbcfg`.

| Command | What it does |
|---|---|
| `check` | Lists the creation settings, and every parameter whose value differs from the file. Ends with exit code 3 if anything differs, 0 if not. |
| `apply` | Sets each differing parameter with `update db cfg`, one at a time, and reports any that fail. If Db2 says a change only takes effect after reactivation (SQL1363W), it deactivates and activates the database. If applications are connected, it tells you to do that later instead. |
| `create` | Creates a new database with the creation settings from the file, then applies its parameters (`apply`), then runs `config/<DB>.ddl` if it exists, and finally gives the [application user](#application-user-db2app) its rights on the new database. Refuses if the database exists. If the DDL file fails, the database stays as created so far: fix the file, drop the database and run `create` again. |

Running `apply` again is safe: it only changes what still differs.

### What can be matched and what can't

There are two kinds of settings in a `db cfg`:

- **Creation settings**: territory, code set, collating sequence and page size. Db2 fixes
  them when the database is created. `check` and `apply` compare them and warn if they
  differ, but only a new database can change them (`create`, or `--sample` for a sample
  database).
- **Parameters**: everything with a name in parentheses, such as `LOCKLIST`, `LOGFILSIZ` or
  `SELF_TUNING_MEM`. `apply` sets them.

`apply` copies values with these adjustments:

- `AUTOMATIC(79088)` becomes `AUTOMATIC`. Db2 works out the number itself.
- Computed defaults such as `(MAXAPPLS*8)` become `-1`, which means the same to Db2.
- **Not applied**, because they belong to the other installation:
  - paths (`NEWLOGPATH`, `EXTBL_LOCATION`, `FAILARCHPATH`, …)
  - HADR, TSM and vendor options
  - backup encryption and the SMTP server
  - empty values
- Lines without a parameter name (release level, "pending" states, log paths) are only
  information and are ignored.
- Parameters this Db2 level doesn't know are reported and skipped, as are values shown as
  `NOT APPLICABLE` (such as `NCHAR_MAPPING` of a database that isn't Unicode).
- For `create`, the collation `UNIQUE` becomes `SYSTEM`: `get db cfg` shows the `SYSTEM`
  collation of a database that isn't Unicode as `UNIQUE`.

### The sample database

`./start-db2.sh --sample [NAME]` uses `config/NAME.dbcfg`, or else `config/SAMPLE.dbcfg`:

1. If the database doesn't exist, it runs IBM's `db2sampl` with the file's region code
   (`DB2TERRITORY=49` for territory DE). The image has no German language settings, so
   without this the database would get territory US. `db2sampl` itself already creates UTF-8,
   IDENTITY collation and 8 KB pages.
2. It then runs `./dbcfg.sh apply` on it, even if the database already existed.

`db2sampl` can only create UTF-8 databases with IDENTITY collation and 8 KB pages. If the file
asks for anything else, as `config/SAMPLE1.dbcfg` does, `--sample` stops with an error and
points to `./dbcfg.sh create`. IBM's sample data can't go completely into a database that
isn't Unicode anyway: Db2 refuses its tables with GRAPHIC or VECTOR columns (STAFFG and the
VECTOR tables).

With your current `config/SAMPLE.dbcfg` the result matches the original completely. In a test
with Db2 12.1.6.0, `db2sampl` already matched every parameter except `NCHAR_MAPPING`
(`CHAR_CU32` instead of `GRAPHIC_CU16`), which `apply` then set.


## Starting automatically at boot

`restart: unless-stopped` brings Db2 back if it crashes, but rootless Podman does not start
containers at boot by itself. To make it do so:

```bash
loginctl enable-linger "$USER"                    # lets your user services run without a login
systemctl --user enable --now podman-restart.service
```

Rootful Podman (`sudo`) uses `sudo systemctl enable --now podman-restart.service` instead.
Docker starts containers with a restart policy automatically when the Docker service starts.

## Moving or removing everything

**Moving the data to another folder or disk:**

1. Stop and remove the container: `./stop-db2.sh --down`.
2. Copy the folder with its owners and permissions kept:
   `podman unshare cp -a data /new/place/db2data` (as root: `cp -a`).
3. Set `DB2_DATA_DIR=/new/place/db2data` in `.env`.
4. Run `./start-db2.sh`.

**Removing everything:**

```bash
./stop-db2.sh --down
podman rmi icr.io/db2_community/db2:latest
podman unshare rm -rf data backup     # deletes the instance, all databases and all backups
```

## Deploying on Synology (Container Manager)

This setup also runs on a Synology NAS with Container Manager, which is Docker. The
steps below cover what is different there. Everything else in this README applies as well:
use `sudo docker` where it says `podman`.

### 1. Check that the NAS can run it

| Requirement | Why |
|---|---|
| **Intel or AMD CPU (x86-64)** | IBM doesn't publish the Db2 image for ARM, so many "j" and value models can't run it. Check *Control Panel → Info Center → General → CPU*. |
| **8 GB of RAM or more** | Db2 needs at least 2 GB for itself, on top of DSM and other packages. |
| **DSM 7.2 or later with Container Manager** | Earlier versions have no compose projects. |
| **A trial start before real data** | Some models run old Linux kernels. Db2 usually works on them, but IBM doesn't test it there. |

### 2. Prepare the folders

On a **Btrfs** volume, the default copy-on-write behaviour slows databases down and fragments
their files. Do one of the following:

- Put the data on an **ext4** volume, if you have one.
- Create a **new shared folder** with *Enable data checksum for advanced data integrity*
  **turned off**. That turns off copy-on-write for it.
- Over SSH, turn copy-on-write off on the **still empty** data folder:
  `sudo chattr +C /volume1/docker/db2/data`. It only applies to files created after that.

Create the folder layout, for example with File Station:

```
/volume1/docker/db2/          project folder: docker-compose.yml, .env, scripts
/volume1/docker/db2/data      DB2_DATA_DIR
/volume1/docker/db2/backup    DB2_BACKUP_DIR
```

### 3. Copy the files

Copy `docker-compose.yml`, `.env`, `start-db2.sh`, `stop-db2.sh`, `update-db2.sh`,
`dbcfg.sh`, `README.md` and the `custom/` and `config/` folders into the project folder. Don't copy `data/` or `backup/`. File Station hides
files starting with a dot, so copying over SSH is easier. Turn SSH on under
*Control Panel → Terminal & SNMP*, then run:

```bash
scp -r docker-compose.yml .env *.sh README.md custom config <user>@<nas>:/volume1/docker/db2/
ssh <user>@<nas> 'chmod 600 /volume1/docker/db2/.env; chmod +x /volume1/docker/db2/*.sh /volume1/docker/db2/custom/*.sh'
```

### 4. Adjust `.env` on the NAS

```ini
DB2_DATA_DIR=/volume1/docker/db2/data
DB2_BACKUP_DIR=/volume1/docker/db2/backup
DB2INST1_PASSWORD=<a real password>
```

A NAS is usually reachable from your whole network, so don't keep a test password. The `:Z`
on the folder mounts in `docker-compose.yml` can stay: it only matters with SELinux, which
DSM doesn't use.

### 5. Create the project

In *Container Manager → Project → Create*:

1. **Project name: `db2`, the same as the folder name.** The scripts run compose inside the
   folder, and compose takes the project name from the folder name. If the two names
   differ, the scripts and the UI manage two different projects, and they clash over the
   container name `db2`.
2. **Path:** `/volume1/docker/db2`. Container Manager finds the existing
   `docker-compose.yml` and asks whether to use it; say yes.
3. Skip the web portal settings. Db2 isn't a web application.
4. Finish. The first start downloads about 3 GB and creates the instance. Under
   *Container → db2 → Log*, wait for `Custom scripts completed`. Then create the databases
   over SSH, as in [First start](#first-start), step 4 (with `sudo`).

Container Manager applies `privileged: true` from the compose file; you don't need to set
anything extra for it. Instead of steps 1 to 4 you can also run `sudo ./start-db2.sh` over SSH.
The project then appears in Container Manager by itself.

### 6. Network

- Clients connect to `<nas-ip>:50000` (or the `DB2_PORT` you chose).
- If the DSM firewall is on, allow TCP on that port under
  *Control Panel → Security → Firewall*.
- Don't forward the port on your router to the internet.

### 7. Operation: UI or scripts

| Task | Container Manager | SSH, in `/volume1/docker/db2` |
|---|---|---|
| Start | *Project → db2 → Start* | `sudo ./start-db2.sh` |
| Stop | *Project → db2 → Stop*: **not clean**, Db2 gets only a few seconds | `sudo ./stop-db2.sh` |
| Update | *Stop*, then *Build* (pulls the new image) | `sudo ./update-db2.sh --backup` |
| Logs | *Container → db2 → Log* | `sudo docker logs -f db2` |
| Db2 shell | *Container → db2 → Terminal*, then `su - db2inst1` | `sudo docker exec -it db2 su - db2inst1` |

- **Stop and update with the scripts.** The UI stops the container without `db2stop`, so Db2
  runs crash recovery on its next start.
- **An update from the UI does only half the job.** IBM's startup script updates the instance,
  but not the databases. After an update from the UI, run the database steps from
  [Manual upgrade](#manual-upgrade) (`db2updvNN`, and `UPGRADE DATABASE` after a new major
  release). `update-db2.sh` does all of this.
- The scripts need `sudo`, because Docker on DSM runs as root. They find Docker by
  themselves, whether DSM provides `docker compose` or the standalone `docker-compose`.
- Starting at boot needs nothing extra. Docker on DSM starts containers that have
  `restart: unless-stopped`.
- **Hyper Backup and snapshots** of the data folder are only consistent if Db2 was stopped
  first. Otherwise, back up with Db2 itself into `backup/` (see
  [Backup and restore](#backup-and-restore)) and let Hyper Backup save that folder.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| The container keeps restarting and the log mentions kernel parameters, `sysctl` or IPC | Rootless Podman isn't allowed to set them. Run as root (see [Prerequisites](#prerequisites)). |
| `Permission denied` on `/database` | SELinux label or owner is wrong. Keep `:Z` in `docker-compose.yml`. Don't mix rootless and root on the same data folder. |
| `SQL6031N` or an error about `db2nodes.cfg` after a recreate | The hostname changed. Set `DB2_HOSTNAME` back to its first value, or fix the hostname in `data/config/db2inst1/sqllib/db2nodes.cfg`. |
| `SQL1032N No start database manager command was issued` | Db2 isn't running yet or was stopped. Wait for `Custom scripts completed` in `podman logs db2`, or run `db2start`. |
| `SQL5035N The database must be upgraded` | The instance is on a newer release than the database. Run `./update-db2.sh`, or `db2 upgrade database <db>`. |
| `podman-compose up` uses the wrong instance name | A shell variable is overriding `.env`. Check `env \| grep DB2`. |
| The port is already in use | Another Db2 or service is using 50000. Change `DB2_PORT`. |
| The update script times out waiting for setup | Look at `podman logs db2` and `db2diag.log`. A major-release upgrade of the instance can take longer. Rerunning the script is safe. |
| An instance created by hand with `db2icrt` inside the container is gone or won't start after an update | Only the instance in `.env` survives a recreate. Run extra instances in their own containers (see [One container per instance](#one-container-per-instance)). Restore its databases from a backup into a new container of their own. |
| `SQL30082N Security processing failed ... (24) USERNAME AND/OR PASSWORD INVALID` for `db2app` | The user isn't set up. Check that `DB2APP_PASSWORD` is set, then run `podman exec db2 /var/custom/10-db2app-user.sh` and read its output. |
| `SQL1060N` or `SQL0551N` for `db2app` on a database | The database was created after the last start, so it has no grants yet. Run `podman exec db2 /var/custom/10-db2app-user.sh`. |
| You aren't sure which version is running | `podman exec db2 su - db2inst1 -c db2level` |
