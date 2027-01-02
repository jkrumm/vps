# File map

```
compose.networking.yml        Networking/proxy (cloudflared, Traefik, socket-proxy, RollHook)
compose.infra.yml             Databases (Postgres, Valkey) — internal-only, no exposed ports
compose.monitoring.yml        Monitoring (ClickStack, Dozzle, host-agent + host-probe built from agent/, Watchtower, Umami + two socket-proxy instances)
compose.dev.yml               Local dev (Valkey + MariaDB + ClickStack with ports exposed; Postgres is the mini's Homebrew server, not here)
apps/weatherorb/compose.yml        weatherorb-site — nginx:alpine serving `site/` read-only; apex + www routers (www → apex 301). No RollHook, no registry, no env file (V1's edge/account/egress/probe were removed 2026-11-17)
apps/weatherorb/site/index.html   the page: the name and "WeatherOrb is being rebuilt."
apps/basalt-ui-marketing/compose.yml  basalt-ui.com marketing site (Astro docs) — managed by RollHook
apps/basalt-ui-draw/compose.yml  basalt-ui-draw: the hosted Draw API, Postgres schema `basalt_ui_draw` and bucket prefix `draw/prod/`, own `.env` (`make basalt-ui-draw-env`). RollHook-managed.
apps/email-gateway/compose.yml  email-gateway (Bun + SES) — sends FPP contact-form + daily-analytics + SY Serendipity charter-request emails. RollHook-managed.
apps/imgproxy/compose.yml     imgproxy — image CDN (resize/convert) over a private B2 bucket, served at img.DOMAIN
apps/shutterflow/compose.yml  shutterflow-share (shutterflow.app) + signed shutterflow-imgproxy (cdn.shutterflow.app) — RollHook-managed; source repo is private, first image pushed by hand from the source (see its compose header). Plus the `/releases` update-feed mount (`RELEASES_DIR`) on shutterflow-share, and shutterflow-key-broker (internal only, own env file key-broker.env, deployed stop-then-start by `make shutterflow-key-broker-deploy TAG=<sha> SRC_DIR=<dir>` via apps/shutterflow/scripts/key-broker-deploy.sh; behind the `key-broker` compose profile, so RollHook's share rollout never touches it; `make shutterflow-up` keeps the running image and skips a broker that has no container)
apps/photo-gallery/compose.yml  photo-gallery — static Astro gallery served by nginx from /home/jkrumm/photo-gallery-dist (rsynced from laptop via photo-flow CLI)
apps/fpp/compose.yml          FPP — MariaDB (port 33306 exposed for Vercel) + fpp-server + fpp-analytics + updater sidecar + fpp-api (v9 beta host), all RollHook-managed
apps/fpp/scripts/setup-mariadb.sh    Idempotent fpp user/grants — run via make fpp-mariadb-setup
apps/fpp/scripts/backup-mariadb.sh   mariadb-dump → S3 (verified before the Kuma push ping)
apps/fpp/scripts/restore-mariadb.sh  PROD restore from S3 — gated DR tool, NO make target (docs/disaster-recovery.md)
apps/fpp/scripts/restore-mariadb-local.sh  Dev — non-interactive S3 → local mariadb (DR validation + seeding)
apps/fpp/scripts/sync-mariadb-from-vps.sh  Dev — ssh vps + docker exec mariadb-dump → local mariadb (fresh, no S3)
apps/fpp/scripts/beta-refresh.sh  v1 MariaDB dump → beta Postgres via the importer's --replace — run via make fpp-beta-refresh
apps/fpp/scripts/v1-freeze.sh        Stop / restore v1's writes — run via make fpp-v1-freeze / fpp-v1-thaw
apps/fpp/scripts/cert-sync.sh        Extract *.free-planning-poker.com cert from traefik/acme.json + FLUSH SSL
apps/fpp/fail2ban/                   filter + jail configs installed by setup.sh
apps/fpp/certs/                      gitignored — populated by cert-sync.sh, mounted RO into mariadb
traefik/traefik.yml           Static config: entrypoints, ACME (DNS-01/Cloudflare)
traefik/dynamic/middlewares.yml  rate-limit, retry (RollHook routers), security-headers (-base: entrypoint, -strict: share)
scripts/traefik-sync.sh          publishes traefik/dynamic to traefik/live, the watched directory
traefik/acme.json             TLS certs — gitignored, chmod 600, auto-managed by Traefik
scripts/setup.sh              Server provisioning (user, SSH, sysctl, UFW, Docker, networks, cron, fail2ban)
config/postgres/cluster.yaml  The VPS's Postgres declared: roles, grants, schemas, default privileges — make pg-plan / pg-apply (dotfiles tool)
scripts/pg-ro-grants.sql      SELECT for the <schema>_ro roles on existing tables and sequences (make pg-ro-grants)
scripts/pg-fresh-build.sh     Scratch cluster from that declaration + newest dump must plan in sync (make pg-fresh-build, mini)
scripts/backup-pg.sh          pg_dump → S3 (verified before the Kuma push ping)
scripts/backup-email-gateway.sh  SQLite `.backup` snapshots of mail.sqlite (required) + email-gateway.sqlite (old store, while it exists) → tar.gz → S3 `backups/vps/email-gateway/`
scripts/backup-key-broker-state.sh   tar of the shutterflow-key-broker-state volume (the broker's purge ledger, read-only through a one-shot alpine container) → S3 `backups/vps/key-broker-state/`
scripts/backup-draw-objects.sh   Server-side copy of `draw/prod/` into `backups/vps/draw-objects/` (same bucket), fails when the copy holds fewer keys than the source
scripts/lib-backup.sh         Sourced by the backup scripts and restore-mariadb.sh: the Kuma push (three tries), the whole-SQL-dump check; test: scripts/test_backup_restore.sh
scripts/health-pg.sh          SELECT 1 → Uptime Kuma push ping (per-minute liveness)
scripts/db-counts.sh          Exact per-table COUNT(*) (Postgres + MariaDB) — read-only, diff-friendly verification (make db-counts)
scripts/setup-gh-runner.sh    Idempotent per-repo Actions runner for private repos — gh-runner user, rootless Docker, network rule (no prod containers), headless Chromium + WebKit libraries, systemd unit (make gh-runner-setup / gh-runner-remove REPO=…, docs/gh-runner.md)
scripts/setup-step-user.sh    Idempotent user for test steps the mini sends here — rootless Docker, network rule, user.slice CPU weight; --remove (make step-user-setup / step-user-remove, docs/gh-runner.md → Test steps)
scripts/lib-rootless-user.sh  Shared by the two setup scripts: unprivileged user, rootless Docker, nftables rule that refuses it prod
scripts/gh-runner-sync.sh     Registers the runner(s) of every private repo with workflows, per-repo count in instances(), then reapply (make gh-runner-sync, runs where gh is authenticated)
scripts/gh-runner-clean.sh    Trims a runner's old bin/externals and _work/_update left by self-updates, superseded-toolchain build caches, old _diag logs and bun cache entries, pytest leftovers, the apt cache (cron/docker-prune, root, daily)
scripts/exp-sweep.sh         Removes ~/exp<issue>, ~/agw<issue> and ~/<name>-<issue> scratch of closed Issues, else idle 2 days (cron/docker-prune 04:45, root; test: scripts/test_exp_sweep.sh)
scripts/factory-leads.sh     The room for factory lead containers: walled network, capped slice, folders, herdr-core, boot unit; `trim` drops what leads leave (make factory-leads; test: scripts/test_factory_leads.sh)
scripts/disk-pressure.sh     At 82 % disk use or over: build caches to 3 GB, unused prod images >12 h, runner containers >24 h (cron/docker-prune every 15 min, root; test: scripts/test_disk_pressure.sh)
scripts/prune-images.sh     Removes unused prod images older than N hours, never RollHook's (tagged under its host): cron 04:30 (48 h), disk-pressure (12 h), make prune (0 h) (test: scripts/test_prune_images.sh)
scripts/disk_budget.py       Daily disk budget check: sum of caps under 78 %, measure every row, one signal per over-cap owner (cron/docker-prune 05:00; test: scripts/test_disk_budget.py)
config/disk-budget.json      The budget table as data: row, paths, owner, cap_gib, class, enforced_by (docs/disk.md has the same table)
scripts/gh-runner-watchdog.sh Restarts runners stuck in reconnect back-off, pushes for a failed or inactive one — installed by setup as a 5-min systemd timer
scripts/restore-pg.sh         PROD restore from S3 — gated DR tool, NO make target (docs/disaster-recovery.md)
scripts/restore-pg-local.sh   Dev — non-interactive S3 → local whole-DB restore (DR validation + seeding)
scripts/backup-pg-dev.sh      Mac mini Postgres → HomeLab nightly backup (globals, per-DB dumps, counts.tsv, SHA256SUMS; keep 14) — make dev-pg-backup
scripts/backup-factory-files.sh  Last step of the mini backup: the factory's blobs, marks, pictures, thread files, plan stores and agent memory → HomeLab, checked against the names in the database; test: scripts/test_backup_factory_files.sh
scripts/restore-drill-pg-dev.sh  Restore drill of the newest mini backup into scratch DBs, counts vs source — make dev-pg-restore-drill
scripts/lib-pg-dev.sh         Shared by the dev-pg scripts: picks the live server per run (container `postgres`, else the bare Homebrew server) and runs the client binaries against it
scripts/health-pg-dev.sh      Mini Postgres readiness probe for the devhost heartbeat — make dev-pg-health
scripts/pg-counts.sh          Exact row counts + relation-kind counts of ONE database (drill); pg-counts.sql is the shared SQL the backup runs inside the dump's snapshot
launchd/                      LaunchAgent templates of the mini: nightly Postgres backup and the factory's daytime dump (make dev-pg-launchd), GitHub Actions telemetry poller (make gh-actions-launchd) and its env template
scripts/gh-actions-telemetry.py  GitHub Actions runs/jobs/runner load → ClickStack OTLP, one poll tick (tests: scripts/test_gh_actions_telemetry.py) — docs/observability.md → CI telemetry
mini-services.yaml            This repo's entries in the mini's service registry (the telemetry poller)
scripts/sync-pg-schema-from-vps.sh  Dev — generic per-schema sync (SCHEMA=argo); least-priv, app role only
scripts/firewall.sh           UFW status — provider-level firewall configured via hosting panel
scripts/seed-cron-env.sh      Materializes cron/*.env.tpl → /etc/vps/*.env, chmod 600 — run via make cron-env-seed
scripts/hyperdx-agent-setup.sh  Prod — idempotent HyperDX agent user + accessKey setup, MCP smoke test (make hyperdx-agent-setup)
scripts/hyperdx-dev-bootstrap.sh  Dev — idempotent local HyperDX user + accessKey bootstrap, MCP smoke test (make hyperdx-dev-bootstrap)
clickstack/stop-order.sh      ClickStack's PID 1: stops the collector before ClickHouse and MongoDB (docs/observability.md → Stopping ClickStack); test: scripts/test_clickstack_stop.sh
docs/clickstack-upgrade.md    ClickStack version bump: snapshot, rehearsal on the mini, bump, way back
scripts/clickstack-snapshot.sh  Prod — snapshot both ClickStack volumes (make clickstack-snapshot); dev — restore one into dev (make clickstack-rehearse-restore); test: scripts/test_clickstack_snapshot.sh
scripts/hyperdx-webhook-setup.sh  Prod — idempotent ntfy webhook ("ntfy alerts", topic `alerts`) setup, token from op://common/ntfy/TOKEN (make hyperdx-webhook-setup)
scripts/hyperdx-sync.sh       Dashboards + alerts-as-code over REST v2 — export/apply (make hyperdx-export / hyperdx-apply; test_hyperdx_sync.py)
scripts/gen-standard-observability.py  Dashboard + three alerts of every registry entry marked standard (make gen-standard; test_gen_standard_observability.py)
observability/dashboards/     Dashboard JSON source of truth — see observability/README.md
observability/templates/      Template of the generated per-service dashboard and alerts
observability/services.yaml   Telemetry service registry — every service.name that emits, with namespace, host, env, repo, signals (contract: docs/observability.md)
observability/alerts/         Alert JSON source of truth — same export/apply loop (docs/observability.md); every telemetry app has an error alert on the `Factory door` webhook, routed to its repo by a door route named after the alert (docs/observability.md → Per-app error alerts)
cron/pg-backup                Postgres backup, daily 03:00
cron/pg-health                Postgres liveness heartbeat, every minute — sources /etc/vps/pg-health.env (no op run — rate limits)
cron/pg-health.env.tpl        op template for the seeded pg-health cron env (materialized via make cron-env-seed)
cron/fpp-mariadb-backup       MariaDB backup, daily 03:30
cron/email-gateway-backup     email-gateway SQLite backup, daily 03:45
cron/draw-objects-backup      Draw object copy, daily 03:50
cron/key-broker-state-backup  Key broker purge-ledger backup, daily 03:55
cron/fpp-cert-sync            MariaDB TLS cert sync, every 6h
cron/docker-prune             Daily prune: 04:30 prod daemon (images >48h unused except RollHook's, build cache capped 3 GB, never volumes), 04:35 gh-runner rootless daemon (images, volumes without the vps.prune.keep label, cache capped 3 GB — `--filter until=` matches nothing on this engine), 04:40 scripts/gh-runner-clean.sh, 04:45 scripts/exp-sweep.sh, 05:00 scripts/disk_budget.py; every 15 min scripts/disk-pressure.sh (acts only at >=82 %) (make cron-install; budget table: docs/disk.md)
cron/factory-leads            Daily 04:50: scripts/factory-leads.sh trim
cron/disk-watch               Root-disk alert every 15 min: ntfy `alerts` at >= 80 % of bytes or inodes (scripts/disk-watch.sh, env seeded from cron/disk-watch.env.tpl)
config/journald-vps.conf      journald SystemMaxUse=1G (setup.sh, make journald-install)
README.md → Secrets           All secret variable names with setup instructions (no values in repo)
Makefile                      Operational shortcuts (`PIN_SH`/`pin_all` = the one image-pin helper every RollHook `<app>-up` uses)
.github/workflows/ci.yml      CI: `make check` on every push/PR
scripts/run-parallel.sh       Runs the `_check-*` parts of `make check` side by side, output whole per part
scripts/lint-compose.py       Compose-invariants linter (part of `make check`)
scripts/telemetry-lint.py     Telemetry registry vs prod ClickHouse, alert/dashboard drift and three standing queries; prints factory finding lines (make telemetry-lint / findings; rules unit-tested in test_telemetry_lint.py, part of `make check`)
```
