# ClickStack upgrade: snapshot, rehearsal, bump, way back

The all-in-one image migrates Mongo (dashboards, alerts, sources, users, webhooks) and the ClickHouse schema in
place, and the old version may not read migrated state: re-pinning the old tag alone is no way back. The way back
is the snapshot taken before the bump. `observability/` covers only part of Mongo (not sources, connections, users
or webhook secrets). Nothing backs the snapshot up off the VPS.

## When to bump

A newer `clickhouse/clickstack-all-in-one` tag exists and its release notes (every version in between) were read.

## Inventory (VPS)

```bash
docker inspect clickstack --format '{{.Image}} {{.Config.Image}}'
docker exec clickstack printenv CODE_VERSION
docker exec clickstack cat /etc/otel/supervisor-data/effective.yaml > ~/clickstack-effective-before.yaml
```

## Snapshot (VPS)

```bash
cd ~/vps && git pull --ff-only && ENV=prod make clickstack-snapshot
```

Run it before the bump commit is pulled. It stops `clickstack`, tars `vps_clickstack-db` and
`vps_clickstack-ch-data` into `~/clickstack-snapshots/<UTC>/` (with `TAG` and `SHA256SUMS`), starts the same
container again and deletes the previous snapshot. A failed run starts ClickStack and removes its partial
directory. ClickStack is down for the stop, the tars and the start (8.5 to 9 minutes at 9 GB, see the table below): the HyperDX Kuma monitors go down, no alert is evaluated, telemetry from apps and
browsers sent meanwhile can be lost, and host-agent queues host metrics. The snapshot holds users, password hashes
and webhook tokens: it stays in the home directory (mode 700). The stop runs
`clickstack/stop-order.sh` (collector, then ClickHouse and MongoDB), so both databases are shut down when the tar
starts. `docker logs clickstack` names a process that was given up on after 25 s: the snapshot is then only a
crash-consistent image, as with a container created before that script.

The same day, copy it to the mini and delete it on the VPS: the disk budget holds no room for it (`docs/disk.md`).
On the mini:

```bash
S=<UTC>; mkdir -p -m 700 ~/clickstack-wayback && scp -rp "vps:clickstack-snapshots/$S" ~/clickstack-wayback/
(cd ~/clickstack-wayback/$S && shasum -a 256 -c SHA256SUMS) && ssh vps "rm -rf clickstack-snapshots/$S"
```

Keep the copy until the bump has held, then delete it: it holds prod's users and tokens.

## Rehearsal (mini, `~/SourceRoot/vps`, `ENV=dev`)

```bash
make clickstack-down
make clickstack-rehearse-restore SNAPSHOT=$HOME/clickstack-wayback/<UTC>
CLICKSTACK_TAG=<target> make clickstack-up
until docker inspect clickstack --format '{{.State.Health.Status}}' | grep -qx healthy; do sleep 5; done
```

The restore saves the dev volumes to `~/clickstack-dev-backup/<UTC>/` first and points every restored webhook at
a refused localhost address: the restored alerts see no new data and would page. Pass `CLICKSTACK_TAG=<target>` to
every `make clickstack-*` command until the rehearsal ends, or the container is recreated on the old tag over
migrated volumes. `CLICKSTACK_DEV_MEM=4g` raises the 2g cap (the Colima VM must hold it; 2g held 2.49.0 on the restored data at 1.2 to 1.4 GiB). Run the `make clickstack-*` targets from the main checkout (`~/SourceRoot/vps`), the only path the Colima VM mounts (`clickstack-mounts-check` fails elsewhere).

Checks:

1. Processor lists: compare `docker exec clickstack cat /etc/otelcol-contrib/config.yaml` (base) and
   `/etc/otel/supervisor-data/effective.yaml` (merged) with `clickstack/otel-custom.yaml`. Our lists replace the
   base ones, so a processor the new base added must be added there (the header of that file).
2. `make hyperdx-apply ENV=dev`. The restored Mongo holds prod's users: first put the agent user's key
   (`secrets-run read op://vps/clickstack/AGENT_ACCESS_KEY`) into `HYPERDX_LOCAL_ACCESS_KEY` in
   `~/.config/hyperdx/local.env`, keeping a copy of the file.
3. Alert and tile where-clauses with quoted comparisons (`rg "(>=|<=|>|<) '[0-9]" observability`): their results can
   change between versions (2.48 did). Run each such tile over one closed window on both sides, with
   `agw hdx query clickstack_query_tile '{"dashboardId":…,"tileId":…,"startTime":…,"endTime":…}' --env local` and
   `--env prod` (the ids are the same), and compare `data`, not `statistics`.
4. `agw hdx rest /webhooks --env local` lists the restored webhooks, muted. Delivery is not testable in dev (the door
   needs prod's allowlist); read it in the bump.
5. TTL clauses of the OTel tables:
   `docker exec clickstack clickhouse-client -q "SELECT name, engine_full FROM system.tables WHERE database = 'default'"`.
6. An OTLP/JSON span through :4319 (no key) and one through :4318 with the ingestion key arrive in `otel_traces`.

Afterwards put dev back and delete the copies of prod data:

```bash
make clickstack-down
make clickstack-rehearse-restore SNAPSHOT=$HOME/clickstack-dev-backup/<first UTC>
rm -rf ~/clickstack-dev-backup          # ~/clickstack-wayback stays until the bump has held
docker volume rm -f vps_clickstack-db-staged   # only exists if a restore was killed; holds unmuted prod data
```

and restore `~/.config/hyperdx/local.env`.

## Bump

Take a fresh snapshot. Then, in one commit: the tag in `compose.monitoring.yml` (`image` and
`TELEMETRY_VERSION`) and the default in `compose.dev.yml` (`make check` fails if they differ). Push, then on the
VPS `git pull --ff-only && ENV=prod make deploy`: it runs `clickstack-recreate`, which waits for the healthcheck
and fails if the container does not get healthy. Then look for orphaned system-log tables
(`docs/observability.md` → System log TTL) and repeat the processor check on prod.

## Way back

Human-only, no make target (as for the databases): it overwrites production, and everything since the snapshot is
lost. Revert the bump commit and push first. Copy the snapshot back from the mini
(`ssh vps "mkdir -p -m 700 clickstack-snapshots" && scp -rp ~/clickstack-wayback/<UTC> vps:clickstack-snapshots/`),
then on the VPS:

```bash
cd ~/vps
S=$HOME/clickstack-snapshots/<UTC>
(cd "$S" && sha256sum -c SHA256SUMS)   # stop here on a mismatch
IMG=clickhouse/clickstack-all-in-one:$(cat "$S/TAG")
docker stop clickstack
for v in clickstack-db clickstack-ch-data; do
  docker run --rm --entrypoint sh -v "vps_$v:/v" "$IMG" -c 'find /v -mindepth 1 -delete'
  docker run --rm -i --entrypoint tar -v "vps_$v:/v" "$IMG" -xf - -C /v < "$S/$v.tar"
done
git pull --ff-only && ENV=prod make clickstack-recreate
```

## Results

### Rehearsal 2.45.0 to 2.49.0

Run on the mini against a snapshot of prod (taken at 2.45.0), dev stack at the target tag.

| Item | Result |
|-|-|
| Date | 2026-12-16 |
| Snapshot gap (minutes) | 8.5 to 9: stopped 17:45:44 UTC, started 17:54:10 UTC and healthy within seconds (script end 17:55:12). Spans by minute: 683 in 17:45, 2 to 36 per minute until 17:53, 422 in 17:54. The tar of the 8.8 GB `clickstack-ch-data` volume took 8 of those minutes |
| Copy to the mini | 7.3 min for 9.4 GB over `ssh vps cat`, checksums OK. `clickstack-rehearse-restore` took 3.3 min (dev backup, then restore) |
| 5a Dev start time | 2.45.0: healthy in 10 s. 2.49.0: healthy 20 s after the container start (33 s more for the image pull); no migration or error line in `docker logs`; no OOM at 2g (1.2 to 1.4 GiB resident) |
| 5b Processor lists | pass: `traces`, `metrics`, `logs/in`, `traces/internal`, `logs/in-internal`, `metrics/internal` carry what `otel-custom.yaml` names; base config identical between 2.45.0 and 2.49.0 apart from the collector 0.155 to 0.165 |
| 5c TTL clauses and data | pass: logs 30 d, traces 30 d, metrics 400 d, sessions 14 d, rollups 30 d; restored data readable (spans by service over the last day). New in 2.49.0 on `otel_traces`, `otel_logs` and `hyperdx_sessions`: `text_index_dictionary_block_size = 8192` in the table settings (prod at 2.45.0 has none): the bump migrates the ClickHouse schema, so the snapshot is the way back |
| 5d `hyperdx-apply ENV=dev` | pass with prod's agent key in `local.env`: exit 0, every dashboard and alert updated or created |
| 5e Quoted comparisons | pass: no alert has one; 18 tiles in 6 dashboards compare a status code with `>= '500'` or `>= '400'` (the basalt-server template and `argo-api`). Each tile run over the same closed window on dev and prod returns the same rows, except `Slowest routes`, whose `LIMIT 30` cut falls on a tie (`GET /weight-log/series` against `GET /skinfold-log`, both p95 9 ms) |
| 5f Webhooks | pass: the restored `Factory door` and `ntfy alerts` are listed (muted). Delivery read in ba-infra-upgrade |
| 5g OTLP | pass: a span through :4319 (no key) arrives with `host.name=mini`; one through :4318 with the ingestion key arrives; without the key :4318 answers 401 |
| Verdict | clean |
