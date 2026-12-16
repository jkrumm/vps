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
directory. ClickStack is down for the stop, the tars and the start (expect about 3 to 6 minutes; the real figure
goes into the table below): the HyperDX Kuma monitors go down, no alert is evaluated, telemetry from apps and
browsers sent meanwhile can be lost, and host-agent queues host metrics. The snapshot holds users, password hashes
and webhook tokens: it stays in the home directory (mode 700). The container's shell ignores SIGTERM, so both
databases are killed after Docker's grace period, as on every recreate, and recover from their journals on the
next start: the snapshot is a crash-consistent image.

## Rehearsal (mini, `~/SourceRoot/vps`, `ENV=dev`)

```bash
make clickstack-down
S=<UTC>; mkdir -p -m 700 ~/clickstack-snapshots && scp -rp "vps:clickstack-snapshots/$S" ~/clickstack-snapshots/
make clickstack-rehearse-restore SNAPSHOT=$HOME/clickstack-snapshots/$S
CLICKSTACK_TAG=<target> make clickstack-up
until docker inspect clickstack --format '{{.State.Health.Status}}' | grep -qx healthy; do sleep 5; done
```

The restore saves the dev volumes to `~/clickstack-dev-backup/<UTC>/` first and points every restored webhook at
a refused localhost address: the restored alerts see no new data and would page. Pass `CLICKSTACK_TAG=<target>` to
every `make clickstack-*` command until the rehearsal ends, or the container is recreated on the old tag over
migrated volumes. `CLICKSTACK_DEV_MEM=4g` raises the 2g cap (the Colima VM must hold it).

Checks:

1. Processor lists: compare `docker exec clickstack cat /etc/otelcol-contrib/config.yaml` (base) and
   `/etc/otel/supervisor-data/effective.yaml` (merged) with `clickstack/otel-custom.yaml`. Our lists replace the
   base ones, so a processor the new base added must be added there (the header of that file).
2. `make hyperdx-apply ENV=dev`. The restored Mongo holds prod's users: first put the agent user's key
   (`secrets-run read op://vps/clickstack/AGENT_ACCESS_KEY`) into `HYPERDX_LOCAL_ACCESS_KEY` in
   `~/.config/hyperdx/local.env`, keeping a copy of the file.
3. Alert and tile where-clauses with quoted comparisons (`rg '"' observability/alerts observability/dashboards`,
   then the same in the UI): their results can change between versions (2.48 did).
4. Send a test webhook from the UI to a throwaway receiver.
5. TTL clauses of the OTel tables:
   `docker exec clickstack clickhouse-client -q "SELECT name, engine_full FROM system.tables WHERE database = 'default'"`.

Afterwards put dev back and delete the copies of prod data:

```bash
make clickstack-down
make clickstack-rehearse-restore SNAPSHOT=$HOME/clickstack-dev-backup/<first UTC>
rm -rf ~/clickstack-dev-backup ~/clickstack-snapshots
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
lost. Revert the bump commit and push first, then on the VPS:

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

| Item | Result |
|-|-|
| Date | |
| Snapshot gap (minutes) | |
| Dev start time | |
| Processor lists | |
| `hyperdx-apply ENV=dev` | |
| Quoted comparisons | |
| Test webhook | |
| TTL clauses | |
| Verdict | |
