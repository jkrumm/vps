# Makefile targets

Environment is controlled by `.env` (gitignored). Locally: `ENV=dev`. On server: `ENV=prod`.
Secrets: `op run --env-file=.env.tpl` — 1Password vaults: `vps` + `common`.

All container operations go through the Makefile — never raw `docker`/`docker compose` (global rule `docker-makefile.md`). Bare `make` prints an ENV-aware help: targets available in the current ENV are highlighted, prod-only / dev-only targets are listed dimmed under "Requires ENV=…". Prod-only and dev-only targets are gated by `require-prod` / `require-dev` prerequisites and refuse to run with the wrong ENV.

```bash
make                     # show ENV-aware help (default target)
# Primary operations — adapts to ENV automatically
make up                  # dev: compose.dev.yml | prod: networking → infra → monitoring → fpp → email-gateway → photo-gallery → imgproxy (weatherorb, shutterflow, basalt-ui-marketing, basalt-ui-draw are NOT in it: `make <app>-up`, the RollHook ones after their first deploy)
make down                # dev: compose.dev.yml | prod: reverse order

# Targeted restart (prod only — individual stacks)
make networking-up / make networking-down
make infra-up    / make infra-down
make monitoring-up / make monitoring-down
make fpp-up      / make fpp-down   # fpp-up also runs fpp-api-up (skips while fpp-api has no image)
make fpp-api-up                  # the v9 beta service alone, pinned to its running image
make fpp-v1-freeze CONFIRM=yes   # cutover: v1's MariaDB read-only, fpp-server stopped (docs/fpp-api.md)
make fpp-v1-thaw CONFIRM=yes     # reverses the freeze and proves a write
make fpp-beta-refresh            # REPLACES the beta's data with a fresh v1 dump (importer --replace; stops fpp-api meanwhile)
make weatherorb-up    / make weatherorb-down   # the one static page at weatherorb.com (apps/weatherorb/site, nginx, no RollHook)
make imgproxy-up / make imgproxy-down
make shutterflow-key-broker-deploy TAG=<40-char sha> SRC_DIR=<dir>   # build + swap the key broker stop-then-start, back to the previous image if unhealthy; unattended (shutterflow's make deploy calls it over ssh)
make gen-standard             # write the dashboard + 3 alerts of every registry entry marked standard (docs/observability.md → Standard defaults)
make gen-standard-check       # fail when a committed generated file differs (part of make check)
make telemetry-lint           # registry vs prod ClickHouse + standing queries (docs/observability.md → Telemetry lint); mini only, keyless, read-only; non-zero on findings
make findings                 # the same as the factory's hygiene probe runs it: finding lines, exit 0 with findings
make edge-cache-status HOST=example.com   # ✓/✗ checklist for the edge-cache pattern (docs/edge-cache.md)
make edge-cache-apply HOST=example.com    # idempotent provision — DNS, tunnel ingress, Cache Rule; DRY_RUN=1 to preview

# Manual image upgrades — Postgres/Valkey/MariaDB/ClickStack are excluded from Watchtower
make infra-upgrade       # postgres + valkey (run make backup first)
make fpp-mariadb-upgrade # mariadb only (run make fpp-backup first)

# DB schema/user provisioning — idempotent
make pg-plan / pg-apply  # the VPS's Postgres vs config/postgres/cluster.yaml, from the mini or MacBook; apply after make infra-up, before make monitoring-up (the mini's own Postgres: make -C ~/SourceRoot/dotfiles pg-apply)
make pg-fresh-build      # mini: scratch cluster from the declaration + newest dump must plan in sync
make pg-ro-grants        # SELECT for each <schema>_ro role on tables that already exist (mini or MacBook; after a new role or a restore)
make pg-restart          # prod: restart the postgres container in place and wait for healthy (loads a pending restart-only setting; apps error meanwhile)
make fpp-mariadb-setup   # run after make fpp-up
make cron-env-seed       # materialize /etc/vps/*.env for cron jobs from 1Password (re-run after secret rotation)

# FPP TLS cert sync (extracts *.free-planning-poker.com from traefik/acme.json into apps/fpp/certs/)
make fpp-cert-sync       # run once after networking-up; cron does it every 6h

# HyperDX agent access + dashboards/alerts-as-code (see docs/observability.md → "Agent access")
make hyperdx-agent-setup       # prod — idempotent agent user + accessKey setup, MCP smoke test
make hyperdx-dev-bootstrap     # dev — idempotent local user + accessKey bootstrap, MCP smoke test
make hyperdx-webhook-setup     # prod — idempotent ntfy webhook ("ntfy alerts") setup
make hyperdx-export ENV=dev    # export dashboards + alerts → observability/{dashboards,alerts}/*.json
make hyperdx-apply ENV=dev     # validate + upsert (by name) dashboards, then alerts, from those directories
make -s hyperdx-delete ENV=prod KIND=alert NAME='<name>' > backup.json  # delete one alert|dashboard|webhook by exact name; backup.json is the raw API object (apply cannot read it)
make dev-mariadb-up / dev-mariadb-down  # dev — mariadb only (up waits healthy; down = stop, no removal); dev-redis-up / dev-redis-down: the same for valkey. `make up`/`down` act on the whole dev project
make clickstack-up             # dev — start ClickStack on demand (profile `observability`; `make up` skips it; `mem_limit: 2g`, registry budget 1.5 GiB)
make clickstack-down           # dev — stop it again
make clickstack-mounts-check   # dev — assert the config bind mounts are files in the container (run by clickstack-up; the mini VM must mount `clickstack/`, dotfiles `colima/mounts.mini.txt`)
make clickstack-restart        # dev — restart clickstack (fixes a dead local ClickHouse process)
make clickstack-rehearse-restore SNAPSHOT=<dir>  # dev — save the dev volumes, restore a prod snapshot into them (docs/clickstack-upgrade.md)
make clickstack-snapshot       # prod — stop ClickStack, tar both volumes to ~/clickstack-snapshots/, start; keeps one
make traefik-sync        # prod — publish traefik/dynamic to the watched traefik/live (atomic; also run by deploy and networking-up)
make traefik-recreate / clickstack-recreate   # prod — force-recreate one service after a bind-mounted config change (what `make deploy` runs; clickstack waits for healthy)
make cron-install / fail2ban-install          # prod — reinstall cron/* into /etc/cron.d, the MariaDB fail2ban filter + jail (what `make deploy` runs)

# Status + ops
make ps                  # docker ps with name/status/ports
make db-counts           # exact per-table COUNT(*) (Postgres + MariaDB) — diff to verify a sync/restore matches prod
make shell-postgres      # psql shell (dev: the mini's Postgres over /tmp:5432, DB=<name>; prod: op run + the container). make sql-postgres: SQL on stdin
make fpp-shell           # mariadb shell (uses op run with .env.tpl)
make backup              # manual pg_dump → S3 (prod only — guarded)
make fpp-backup          # manual mariadb-dump → S3 (prod only — guarded)

# Dev — local seeding / DR from prod (all dev-only, never touch prod)
make restore-local       # pull latest (or BACKUP_FILE=) S3 pg backup → the mini's Postgres. Drops and restores the dump's schemas in ${POSTGRES_DB}, never the database.
make pg-sync-schema SCHEMA=argo  # one schema only (least-priv, leaves other schemas intact)
make fpp-sync-from-prod  # direct ssh+docker exec mariadb-dump from VPS → local (fresh, no S3)
make fpp-restore-local   # pull latest S3 backup into local mariadb (DR drill / seed)
make firewall            # show UFW status and rules

# Mac mini Postgres — the one Homebrew server (agent_workflows lives in it), declared in dotfiles config/postgres/cluster.yaml, dev-only, docs/mini-postgres.md
make dev-pg-backup           # globals + every database + row-count manifest → HomeLab, checksum-verified; nightly via LaunchAgent; the Homebrew server over the socket /tmp:5432
make dev-pg-restore-drill    # newest backup → scratch DBs → exact counts vs the source at backup time → scratch dropped; non-zero on mismatch
make dev-pg-health           # readiness probe (one line, exit 0/1) for the devhost heartbeat
make dev-pg-launchd          # install the 03:15 backup and the factory's daytime dump LaunchAgents (from the main checkout, not a worktree)
make gh-actions-launchd      # install the GitHub Actions telemetry LaunchAgent (every 60 s → ClickStack; main checkout, not a worktree); gh-actions-launchd-remove, gh-actions-telemetry-run (one tick)
make factory-leads       # prod — the lead containers' network walls, capped slice, folders, herdr-core and boot unit (what `make deploy` runs)
make journald-install    # prod — journal size cap (config/journald-vps.conf) + vacuum
make gh-runner-setup REPO=jkrumm/<repo> [N=2]  # prod — self-hosted Actions runner (instance) for one private repo (token on stdin, docs/gh-runner.md); gh-runner-remove undoes it, gh-runner-reapply re-runs setup for all
make gh-runner-sync      # mini/MacBook (needs gh) — register a VPS runner for every private repo with workflows, then reapply on the VPS; DRY_RUN=1 previews

make step-user-setup     # prod — the user for test steps the mini sends here (rootless Docker, no prod access; docs/gh-runner.md → Test steps); step-user-remove deletes it and its home

# Restoring PROD from S3 has NO make target by design (it overwrites production).
# Gated, human-only DR scripts: scripts/restore-pg.sh + apps/fpp/scripts/restore-mariadb.sh
# → see docs/disaster-recovery.md

# Deploy config changes to server
git push && ssh vps "cd ~/vps && git pull"
```

> **SSH:** Tailscale only — enforced by UFW (default-deny inbound, only `tailscale0` allowed in), **not** by sshd's bind address: sshd may listen on all interfaces. Never set `ListenAddress` to the Tailscale IP (sshd fails at boot when `tailscale0` is late — a lock-out). Proof: `make firewall`. `ssh vps` uses the Tailscale IP from `~/.ssh/config`.
