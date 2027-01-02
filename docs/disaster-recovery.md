# Disaster Recovery — restoring PRODUCTION data from S3

> Restoring prod **overwrites the live database**. This is a last-resort
> operation. There is **no `make` target** for it on purpose. Read this whole
> page before you touch anything.

## What is allowed (and what isn't)

| Operation | How | Guarded? |
|-|-|-|
| Backup prod → S3 | `make backup` / `make fpp-backup` (+ nightly cron); mail stores and drawings by cron only (`cron/`) | no — safe |
| Local ← prod (db→db) | `make pg-sync-schema SCHEMA=…`, `make fpp-sync-from-prod` | dev-only, never touches prod |
| Local ← S3 | `make restore-local`, `make fpp-restore-local` | dev-only, never touches prod |
| Verify counts | `make db-counts` | read-only, both envs |
| **Prod ← S3 (restore)** | **scripts below — no make target** | **heavily gated** |
| Mail stores, drawings ← S3 | the commands below, typed on the VPS | no script, no gate |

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

The prod databases are reachable only on the VPS, so a recovery runs there, with
`BREAK_GLASS=1` to bypass gate 1. Both scripts read the whole dump before they
drop anything. Gates 2 and 3 still run: on the VPS gate 2 passes
silently and gate 3 is the typed confirmation.

## Recovery procedure

### 1. Pick the backup version

```bash
# On the VPS, in ~/vps. bash -c: the variables exist only inside op run.
# postgres | mariadb | email-gateway
op run --env-file=.env.tpl -- bash -c \
  'aws s3 ls "s3://$AWS_S3_BUCKET/backups/vps/postgres/" --endpoint-url "$AWS_S3_ENDPOINT"'
```

Validate the chosen dump **first** without touching prod. On the mini, this restores it into a
scratch cluster and checks it against the declaration:

```bash
BACKUP_FILE=postgres_<db>_YYYYMMDD_HHMMSS.dump make pg-fresh-build
```

The MacBook's way, for the row counts:

```bash
BACKUP_FILE=postgres_<db>_YYYYMMDD_HHMMSS.dump make restore-local   # into the local Postgres
make db-counts                                                      # exact COUNT(*) per table
```

A MariaDB dump: `BACKUP_FILE=mariadb_<db>_YYYYMMDD_HHMMSS.sql.gz make fpp-restore-local` (MacBook).
The two prod restore scripts download the dump and check it is whole before they drop anything; the local restores do not.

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

## The mail stores (email-gateway)

On the VPS, in `~/vps`. The service is down from step 2 to step 4. The stores are in
`/var/lib/email-gateway`, owned by the image's app user (uid 100, gid 101).

```bash
# 1. Fetch and unpack the chosen backup into a private folder.
work=$(mktemp -d)
FILE=email-gateway_YYYYMMDD_HHMMSS.tar.gz WORK="$work" op run --env-file=.env.tpl -- bash -c \
  'aws s3 cp "s3://$AWS_S3_BUCKET/backups/vps/email-gateway/$FILE" "$WORK/backup.tar.gz" --endpoint-url "$AWS_S3_ENDPOINT"'
tar -C "$work" -xzf "$work/backup.tar.gz" && ls -l "$work"
# 2. Stop. Keep the IDs: `make email-gateway-down` would remove the container and with it the image pin.
ids=$(docker ps -q --filter label=com.docker.compose.service=email-gateway)
docker stop $ids
# 3. Keep what is there now, then put each restored store in place. Its old -wal and -shm files
#    belong to the replaced database and would corrupt the restored one.
sudo cp -a /var/lib/email-gateway "/var/lib/email-gateway.before-restore-$(date +%Y%m%d_%H%M%S)"
for db in "$work"/*.sqlite; do
  target="/var/lib/email-gateway/$(basename "$db")"
  sudo rm -f "$target-wal" "$target-shm"
  sudo cp "$db" "$target"
  sudo chown 100:101 "$target"
done
# 4. Start and check.
docker start $ids
make verify APP=email-gateway ENV=prod
rm -rf "$work"
```

Delete the `before-restore` folder once the service is confirmed good: it holds mail.

**Rehearsed 2026-12-25** on the VPS, on a copy: steps 1 and 3 with a temp folder in place of
`/var/lib/email-gateway`, from `email-gateway_20261225_034502.tar.gz`. The service was not stopped
and none was started on the copy. Both stores passed `PRAGMA integrity_check`; rows:

| Store | Tables |
|-|-|
| `mail.sqlite` | jobs 2171, send_log 124, send_events 92, submissions 59, send_bodies 46, templates 7, ses_account 1, idempotency_keys 0 |
| `email-gateway.sqlite` | emails 34, email_enrichments 34, submissions 27, imap_sync_state 2, sync_state 2 |

## The drawings (basalt-ui-draw)

The rows are in the Postgres dump, the objects under `draw/prod/`. The nightly copy
(`scripts/backup-draw-objects.sh`) goes back the same way, reversed. It only adds and replaces,
and it helps against a delete or an application bug, not against the loss of the bucket:

```bash
op run --env-file=.env.tpl -- bash -c \
  'aws s3 sync "s3://$AWS_S3_BUCKET/backups/vps/draw-objects/" "s3://$AWS_S3_BUCKET/draw/prod/" \
     --endpoint-url "$AWS_S3_ENDPOINT" --copy-props metadata-directive'
```

## The mini: its Postgres and the factory's files

Not production: the dev host's backups on the HomeLab (`PG_DEV_BACKUP_DEST`, default
`homelab:/mnt/hdd/backups/vps-mini-postgres`), described in `docs/mini-postgres.md` → Backup. Check
them first with `make dev-pg-restore-drill`. After a lost disk, with the factory's server not running:

1. Restore roles and databases from `globals.sql` and `<db>.dump` in the newest `<UTC timestamp>/`
   folder, before `pg-apply` creates the database. If the HomeLab's copy is gone or wrong, take the files
   from the offsite copy, which the HomeLab's backup container reads. Its newest snapshot is up to a day old.

```bash
umask 077 && mkdir /tmp/restore && cd /tmp/restore
ssh homelab 'docker exec restic-backup restic snapshots --no-lock --latest 1'   # the snapshot ID
dir=/sources/hermes-backup/vps-mini-postgres
ssh homelab "docker exec restic-backup restic ls --no-lock <snapshot> $dir"     # the newest folder
for f in SHA256SUMS globals.sql shared.dump; do
  ssh homelab "docker exec restic-backup restic dump --no-lock <snapshot> $dir/<UTC timestamp>/$f" > "$f"
done
grep -E ' [ *](globals\.sql|shared\.dump)$' SHA256SUMS | shasum -a 256 -c -
```

   Then, per database (`shared` holds the factory):

```bash
psql -X -h /tmp -d postgres -f globals.sql    # one expected error: your own superuser role exists
pg_restore -h /tmp -d postgres -C --exit-on-error -j 4 shared.dump   # -C keeps the database's grants
```
2. Copy the factory's files back. The database holds only their names, so without this step every
   Spec, Report, Concept and Decision opens empty, and the factory's plan stores (`plan-store/`) come back only with this copy. The agents' memory goes back to the Claude Code
   projects folder, one `<project>/memory/` per project:

```bash
rsync -rt --exclude=/agent-memory homelab:/mnt/hdd/backups/vps-mini-postgres/factory-files/ ~/.software-factory/data/
rsync -rt homelab:/mnt/hdd/backups/vps-mini-postgres/factory-files/agent-memory/ ~/.claude/projects/
```

3. Take the factory's newest daytime dump when it is newer than the nightly folder of step 1
   (`docs/mini-postgres.md` → The factory's daytime dump). It replaces schema `factory` only and leaves
   `factory.test_results` empty, which is fine. Files the factory wrote after the nightly copy are not on
   the HomeLab, so those documents open empty.

```bash
ssh homelab 'ls /mnt/hdd/backups/vps-mini-postgres/factory-4h/*.dump | tail -n 1'
scp homelab:/mnt/hdd/backups/vps-mini-postgres/factory-4h/<UTC timestamp>.dump /tmp/factory.dump
pg=/opt/homebrew/opt/postgresql@18/bin
$pg/pg_restore --list /tmp/factory.dump >/dev/null &&
  $pg/psql -h /tmp -d shared -v ON_ERROR_STOP=1 -c 'DROP SCHEMA factory CASCADE' &&
  $pg/pg_restore -h /tmp -d shared --exit-on-error /tmp/factory.dump
rm /tmp/factory.dump
```

4. Keep a restored factory drained, with its loops off, until you have moved its Issue numbers on and closed the Issues that shipped after the dump, so nothing acts on stale data. The newest dump may be some hours old (up to 8 at night; a day without a daytime dump), so you may have Issues to cancel. Started on it with loops on, the factory would act at once, revive leads that no longer exist, start shipped Issues and reuse numbers already on GitHub (about 376 in 22 hours).

   a. Add four lines to the factory's env file, `~/.config/factory/env` (mode `0600`). The first line turns off every loop without a setting of its own; the other three stop the GitHub, launchd and heal pollers:

   ```
   FACTORY_TICK_MS=0
   FACTORY_GITHUB_POLL=off
   FACTORY_LAUNCHD_POLL=off
   FACTORY_SETTLE_POLL=off
   ```

   b. Run two statements against the restored database with `psql -h /tmp -d shared`. The first, in the block below, drains every project's queue. The second moves the Issue-number sequence on by a fixed 2,000. The jump is not the highest number on GitHub: push-shipped repos keep no branch there, and gaps are allowed. The drain only stops new starts, so the loops stay off too. Projects still read `run` afterwards: the whole queue's drain (`queue.global` in `factory capacity get`) wins over them.

   ```sql
   INSERT INTO factory.capacity_queue_states (project,state,set_at,set_by,reason) VALUES ('','drain',now(),'owner','restored from a dump') ON CONFLICT (project) DO UPDATE SET state='drain', set_at=now(), set_by='owner', reason=EXCLUDED.reason, until=NULL, paused=false;
   SELECT setval('factory.issue_numbers', (SELECT last_value FROM factory.issue_numbers) + 2000);
   ```

   c. Start the factory (a checkout newer than the dump applies its migrations on start) and open one Report. Run `factory issue list --state open --limit 500` and compare it with what merged after the dump, using `gh pr list --state merged` for pull-request repos and `git log --since` on `origin/HEAD` for push repos. Close each shipped Issue with `factory issue cancel <id> --shipped-elsewhere true --reason "merged before the restore"`.

   d. Remove the four env lines, restart the factory, check `factory issue list` once more, then lift the drain with `factory queue set run`.

## Postgres major-version upgrade

A new major cannot read the old data directory (`PGDATA`, `pgdata/` in the volume `vps_postgres-data`), so
this is a dump and restore in a maintenance window. Test it on a copy first. A plain `make deploy` of a
bumped image would start the new server on the old folder: follow this order.

1. Stop every app that uses Postgres. On the VPS: `make backup` (still the old version) and note the dump's
   file name.
2. Stop the server and move the old folder aside, where it stays as the way back:

   ```bash
   make infra-down
   docker run --rm -v vps_postgres-data:/data alpine mv /data/pgdata /data/pgdata.old
   ```

3. Move the version pins together: `image: postgres:18` in `compose.infra.yml`, both `postgres:18` in
   `scripts/backup-pg.sh`, the one in `scripts/restore-pg.sh` and the table in `README.md`. The mini's dev
   server (`postgresql@18`: dotfiles, `Makefile`, `scripts/lib-pg-dev.sh`, `scripts/pg-fresh-build.sh`,
   `scripts/telemetry-lint.py`) follows, so it can read the new dumps. Push, then on the VPS `git pull` and
   `make infra-up`: the new server starts on an empty folder.
4. Restore as in "Restore prod" above, steps a to c, with the dump from step 1. Then `make pg-restart`,
   check, and start the apps.

Way back: `make infra-down`, delete the new `pgdata`, rename `pgdata.old` to `pgdata`, revert the pins,
`make infra-up`. Delete `pgdata.old` only once the new version is verified.
