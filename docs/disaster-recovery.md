# Disaster Recovery — restoring a PRODUCTION database from S3

> Restoring prod **overwrites the live database**. This is a last-resort
> operation. There is **no `make` target** for it on purpose. Read this whole
> page before you touch anything.

## What is allowed (and what isn't)

| Operation | How | Guarded? |
|-|-|-|
| Backup prod → S3 | `make backup` / `make fpp-backup` (+ nightly cron) | no — safe |
| Local ← prod (db→db) | `make pg-sync-schema SCHEMA=…`, `make fpp-sync-from-prod` | dev-only, never touches prod |
| Local ← S3 | `make restore-local`, `make fpp-restore-local` | dev-only, never touches prod |
| Verify counts | `make db-counts` | read-only, both envs |
| **Prod ← S3 (restore)** | **scripts below — no make target** | **heavily gated** |

Nothing else writes to prod. The dev syncs always replace the **whole schema**
(Postgres, `pg-sync-schema`) or the whole MariaDB database — there is no partial/table-level
operation to reason about. The whole-DB Postgres sync was retired: the mini's Postgres is a
maintained instance (`docs/mini-postgres.md`).

## The guard on the prod-restore scripts

`scripts/restore-pg.sh` and `apps/fpp/scripts/restore-mariadb.sh` refuse to run
unless every gate passes:

1. **No passwordless sudo, unless `BREAK_GLASS=1`.** If `sudo` needs no password
   (the VPS runs NOPASSWD sudo), the script aborts. This blocks accidental runs on
   the server.
2. **Sudo validation (`sudo -v`).** On a password-protected host it prompts for the
   sudo password. On the VPS it succeeds without a prompt, so it adds no
   interactive step there.
3. **Type the exact database name.** A final typed confirmation. On the VPS this is
   the only interactive gate.

Because of gate 1, the normal path is blocked on the VPS. For a genuine
on-server recovery (the prod DB physically lives on the VPS), set
`BREAK_GLASS=1` to bypass gate 1. Gates 2 and 3 still run: on the VPS gate 2 passes
silently and gate 3 is the typed confirmation.

## Recovery procedure

### 1. Pick the backup version

```bash
# Postgres
op run --env-file=.env.tpl -- \
  aws s3 ls "s3://$AWS_S3_BUCKET/backups/vps/postgres/" --endpoint-url "$AWS_S3_ENDPOINT"
# MariaDB
op run --env-file=.env.tpl -- \
  aws s3 ls "s3://$AWS_S3_BUCKET/backups/vps/mariadb/" --endpoint-url "$AWS_S3_ENDPOINT"
```

Validate the chosen dump **first** without touching prod — restore it locally and
confirm the row counts are sane:

```bash
BACKUP_FILE=postgres_<db>_YYYYMMDD_HHMMSS.dump make restore-local   # dev box
make db-counts                                                      # exact COUNT(*) per table
```

### 2. Restore prod (on the VPS, deliberate)

Postgres, in this order:

```bash
# a. Roles first, from the mini (this repo; the container must be running). They are
#    cluster-level: they survive the drop, but a fresh cluster has none, and the
#    restore needs every schema-owning role to exist.
make pg-apply PG_ARGS=--no-schemas
# b. Restore, on the VPS (ssh vps && cd ~/vps). Drops (--force, disconnects clients) and recreates the database,
#    and restores ownership (no --no-owner): the superuser owns each app schema,
#    and each app role owns its tables and migration journal. GRANTs are not taken from the dump.
BREAK_GLASS=1 BACKUP_FILE=postgres_<db>_YYYYMMDD_HHMMSS.dump \
  op run --env-file=.env.tpl -- ./scripts/restore-pg.sh
# c. Grants again, from the mini. The drop wiped database-level grants (CONNECT, CREATE)
#    and the restore takes none from the dump: an apply sets them, the schema grants
#    and the default privileges. Then `make pg-plan` says in sync.
make pg-apply
#    The read-only roles' SELECT on the restored tables is data the restore did not take:
make pg-ro-grants
#    On a fresh cluster, `make pg-plan` also names a pending restart (statement statistics):
#    `make pg-restart`, on the VPS.
```

MariaDB (interactive filename prompt), then its grants:

```bash
BREAK_GLASS=1 op run --env-file=.env.tpl -- ./apps/fpp/scripts/restore-mariadb.sh
make fpp-mariadb-setup
```

On the VPS there is no sudo prompt (NOPASSWD sudo); type the database name when asked.

### 3. Verify

```bash
make shell-postgres        # spot-check rows per schema
make fpp-shell             # spot-check fpp tables
```

Check Postgres ownership: every app schema owned by the superuser (declared in
`config/postgres/cluster.yaml`), every app table owned by its app role (none by the superuser):

```sql
SELECT n.nspname, pg_get_userbyid(n.nspowner) AS owner FROM pg_namespace n
 WHERE n.nspname NOT LIKE 'pg\_%' AND n.nspname <> 'information_schema' ORDER BY 1;
SELECT schemaname, tableowner, count(*) FROM pg_tables
 WHERE schemaname NOT IN ('pg_catalog','information_schema') GROUP BY 1,2 ORDER BY 1;
```

If a table shows the wrong owner (a restore taken with the old
`--no-owner` behaviour), fix it per table as superuser:
`ALTER TABLE <app>.<t> OWNER TO <app>`, then `make pg-apply` (from the mini).
Schemas stay superuser-owned; do not transfer them to the app role.

## The mini: its Postgres and the factory's files

Not production: the dev host's backups on the HomeLab (`PG_DEV_BACKUP_DEST`, default
`homelab:/mnt/hdd/backups/vps-mini-postgres`), described in `docs/mini-postgres.md` → Backup. Check
them first with `make dev-pg-restore-drill`. After a lost disk, with the factory's server not running:

1. Restore the roles and databases from the newest `<UTC timestamp>/` (`globals.sql`, `<db>.dump`
   with `pg_restore`).
2. Copy the factory's files back. The database holds only their names, so without this step every
   Spec, Report, Concept and Decision opens empty:

```bash
rsync -rt homelab:/mnt/hdd/backups/vps-mini-postgres/factory-files/ ~/.software-factory/data/
```

3. Start the factory and open one Report.

## Postgres major-version upgrade

Same restore mechanism: `make backup`, bump the image tag in
`compose.infra.yml`, then restore into the new container via the gated
`scripts/restore-pg.sh` (or `pg_upgrade` in place). Always test on a copy first.
