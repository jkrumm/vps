# Postgres schema model

All apps share one database (`${POSTGRES_DB}`). Each app gets its own schema and a dedicated user with schema-only access. The superuser can JOIN across schemas natively.

The server's roles, database grants, schemas, extensions and default privileges are declared in
`config/postgres/cluster.yaml` (format and tool: dotfiles `docs/postgres.md`). `make pg-plan` shows what an apply
would change, `make pg-apply` converges, both from the mini or the MacBook: they forward over `ssh vps` to the
container, whose address the deployed checkout prints (`make pg-address`).

Pattern for new apps:
1. Add the password to the 1Password `vps` vault, and the matching `<APP>_DB_PASSWORD` line to `.env.tpl`
   (compose reads it); check `secrets-run read op://…` on the mini
2. In the declaration add a role with that ref, its database privileges (`CONNECT`, plus `CREATE` for a migration
   that runs `CREATE SCHEMA IF NOT EXISTS`), its schema, two default privileges and its `role_settings`, plus a
   `<app>_ro` role (`password: none`) with `CONNECT`, `USAGE` and two default privileges, as the other apps have
3. `make pg-plan`, then `make pg-apply`; commit the file
4. In compose: `DATABASE_URL: postgresql://app:${APP_DB_PASSWORD}@postgres:5432/${POSTGRES_DB}?schema=app`

An apply converges database and schema grants exactly: a grant made by hand is revoked by the next one, so put what
an app needs into the file. A rotated password reaches the server by `make pg-apply`, once the mini's secrets cache
holds the new value. Grants on existing tables are data and are not touched: each app role owns its tables.

## Role timeouts

`role_settings` gives every app role `statement_timeout` 30 s and `idle_in_transaction_session_timeout` 60 s, so a
client that sets none is still bounded. They are defaults, not a cap: a startup parameter or `SET` wins, and `pg_dump`
sets both to 0 itself. They apply to sessions opened after the apply. The superuser (backups, apply) has none.

Sized from what the server held when they were set (2026-12): a database under 40 MB, no HTTP request of an
instrumented app slower than 4 s, and the poker API already gives up on a statement after 10 s. No statement
statistics existed yet, so check `pg_stat_statements` before raising or lowering a value.

The settings are per database (`ALTER ROLE ... IN DATABASE`), so `pg_roles.rolconfig` stays empty; read them with
`SELECT setrole::regrole, setconfig FROM pg_db_role_setting WHERE setrole <> 0;`.

## Read-only roles

Each schema has a `<schema>_ro` role: `CONNECT`, `USAGE` on the schema and `SELECT` on its tables and sequences.
New objects get it from the default privileges (for what the app role creates); tables that already existed, and
every table after a restore taken without privileges, get it from `make pg-ro-grants`. The roles have no password,
so nothing can log in over the network as one: a consumer brings a 1Password ref first. As the superuser,
`SET ROLE <schema>_ro` shows what such a login could do. Like every role here it may create temporary tables
(`PUBLIC` keeps `TEMPORARY`).

## Statement statistics

`pg_stat_statements` is preloaded and the extension is declared in the apps' database. `compute_query_id` is
`auto`, `track` is `top` and `track_utility` is `off` (utility statements such as `ALTER ROLE ... PASSWORD` would be
stored with their literals). The library loads at server start only: after a change `make pg-plan` names it as
restart pending, and `make pg-restart` (on the server) loads it. Apps answer errors during the restart: take
`make backup` first, pick a quiet hour away from the 03:00 UTC dump and have no deploy in flight. The slowest
statements, as the superuser (`make shell-postgres`):

```sql
SELECT calls, round(total_exec_time) AS total_ms, round(mean_exec_time) AS mean_ms, left(query, 120)
  FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 10;
```

**Proof.** `make pg-fresh-build` (mini; `BACKUP_FILE=<name>` for an older dump) builds a scratch cluster from the
declaration, restores the newest nightly dump into it and requires `plan` to say in sync. One drift line is expected
there: macOS spells the database locale `en_US.UTF-8`. The dump must be newer than the last declaration change that
a dump carries (schemas, grants, extensions, default privileges): after such an apply run `make backup` on the server
or wait for the nightly one.

**Migration journals — own schema, not the shared `drizzle` schema.** drizzle-kit
(and Prisma) default the migration journal to a single `drizzle` schema owned by
whichever app migrates first. On a shared cluster that's a cross-app collision
*and* breaks after a whole-DB restore (`permission denied for schema drizzle`).
Each Postgres app MUST keep its journal in its own schema: drizzle-kit →
`migrations: { schema: '<app>' }` in `drizzle.config.ts` **and** `migrationsSchema`
in the runtime `migrate()` call (Postgres-only option). The schema stays
superuser-owned; the app role that migrates owns the journal table it creates there — no extra grants needed here. Applied: argo
(`argo.__drizzle_migrations`), basalt-ui-playground, fpp (v9 API; the v1 containers keep their own MariaDB until the cutover).

**Local dev seeding** (do not re-implement in the app repo — delegate to vps):
`make pg-sync-schema SCHEMA=<app>` pulls just that schema from prod over SSH, using the
app's own least-priv role. The convention is fixed: **role name == schema name**, and the
password env var is **`UPPER(schema)_DB_PASSWORD`** (so `argo` → `ARGO_DB_PASSWORD`). App
repos call `make -C ../vps pg-sync-schema SCHEMA=<app> ENV=dev` (argo does not: its
`bun db:sync` copies from the mini). The local side is the mini's Homebrew Postgres (127.0.0.1:5432, as the schema's role). There is no
whole-DB sync: that server is a maintained instance (`agent_workflows` lives in it), so `sync-from-prod` was
retired. `make restore-local` (MacBook-only S3 DR drill) drops and restores the dump's schemas inside `${POSTGRES_DB}`
and leaves every other database alone.

Current schemas:

| Schema | App | User |
|-|-|-|
| public | (main app / reserved) | ${POSTGRES_USER} |
| umami | Umami analytics | umami |
| basalt_ui_playground | basalt-ui-playground | basalt_ui_playground |
| basalt_ui_draw | basalt-ui-draw | basalt_ui_draw |
| argo | retired (kept pending drop, see `docs/retired-argo.md`) | argo |
| shutterflow | shutterflow-share | shutterflow |
| fpp | Free Planning Poker v9 API (v1 stays on MariaDB until the cutover) | fpp |

**UNLOGGED tables (`fpp.room_snapshot`).** `pg_dump` writes an unlogged table's definition (`CREATE UNLOGGED TABLE`) and its rows by default; `scripts/backup-pg.sh` passes no `--no-unlogged-table-data`, so the nightly dump carries them and `scripts/restore-pg.sh` / the restore drill bring them back still unlogged. What an unlogged table lacks is WAL: after a crash or an unclean shutdown Postgres truncates it, and a physical (base-backup) copy would not hold its rows. Nothing here takes one, so the dump is the only backup path. The rows are a cache of live room state, so the app must treat an empty `room_snapshot` as normal, never as an error.

**Mac mini only — own databases, not schemas:** `agent_workflows`, `shared` and the rest are declared in dotfiles
`config/postgres/cluster.yaml` and applied by `make -C ~/SourceRoot/dotfiles pg-apply`; nothing in this repo
provisions the mini's Postgres. Prod has no such databases. Operations: `docs/mini-postgres.md`.
