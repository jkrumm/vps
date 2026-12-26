# Object storage — bucket layout and backup gaps

S3-compatible object storage, bucket `jkrumm`. All paths are prefixed to avoid collisions across sources:

```
jkrumm/
├── backups/vps/
│   ├── postgres/       ← backup-pg.sh (daily cron 03:00, 14-day retention)
│   ├── mariadb/        ← apps/fpp/scripts/backup-mariadb.sh (daily cron 03:30)
│   ├── email-gateway/  ← scripts/backup-email-gateway.sh (daily cron 03:45, SQLite snapshots)
│   ├── key-broker-state/ ← scripts/backup-key-broker-state.sh (daily cron 03:55, tar of the purge-ledger volume)
│   └── draw-objects/   ← scripts/backup-draw-objects.sh (daily cron 03:50, copy of draw/prod/)
├── draw/prod/          ← scenes and share snapshots of basalt-ui-draw, key locked to this name prefix; lifecycle rule deletes hidden versions 3 days after hiding
├── img/                ← imgproxy origin — read-only, name-prefix-locked B2 key (docs/image-cdn.md)
└── weatherorb/
    └── orb-capture-2026-12/  ← one-off archive of the retired ~/orb-capture: a .tar.zst per top-level entry, a sha256 manifest
```

`weatherorb/` is outside every B2 lifecycle rule (`backups/vps/`, `img/`, `draw/prod/`; `README.md`), so the
archive stays until someone deletes it. To restore one
entry, from a shell holding the `AWS_*` variables:
`aws s3 cp s3://<bucket>/weatherorb/orb-capture-2026-12/<entry>.tar.zst - --endpoint-url <endpoint> | zstd -d | tar -x -C <dir>`.

The `draw-objects/` copy lives in the same bucket as its source: it protects against an application bug or a
delete by the app's key, **not** against the loss of the bucket. The 14-day lifecycle rule on `backups/vps/`
expires the copies and the next run copies every object that is still in the source again.

The `key-broker-state/` archive is the shutterflow key broker's purge ledger (`shutterflow-key-broker-state`: closed accounts and their grace periods). Nothing else rebuilds it. A run reads the volume read-only through a one-shot container, so the broker is not stopped. To restore into a scratch directory, from a shell holding the `AWS_*` variables:
`aws s3 cp s3://<bucket>/backups/vps/key-broker-state/<file>.tar.gz - --endpoint-url <endpoint> | tar -xz -C <scratch-dir>`. Put a restored ledger back into the volume only with the broker stopped. The Kuma push variable `UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL` is read from the environment: until `.env.tpl` carries it, a run logs a WARN and pushes nothing.

**Not backed up** (know the gap before a rebuild):

- **`/home/jkrumm/shutterflow-releases`** (host dir, mounted `:ro` at `/releases` into `shutterflow-share`) is the desktop app's update feed: app data owned by the mini's publish script (last five releases, ~300 MB). Never prune by hand; rebuildable by re-publishing. `make shutterflow-up` creates it (jkrumm, 755) before the mount — Docker would create a missing bind source root-owned.
- **`rollhook-data`** holds the SQLite DB, and job logs: deploy history only (images live in the host's Docker). Rebuildable by re-running each app's CI.
- **Postgres roles/globals** are not in the dump; `make pg-apply` recreates them from `config/postgres/cluster.yaml` (DR order: apply → restore → apply, `docs/disaster-recovery.md`).

HomeLab writes under `backups/homelab/` with the same credentials (`common` vault): its restic
repository is `backups/homelab/restic` (HomeLab's `docs/backups.md`, not enumerated here).
