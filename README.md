# vps

Production Docker Compose stack for a VPS (12 vCPU · 24 GB · 180 GB SSD · Ubuntu 24.04). Single-node, no orchestration. Cloudflare Tunnel handles all public ingress — zero inbound ports on the server. Three core compose stacks by concern (networking, infra, monitoring), plus one `apps/<name>/compose.yml` per application.

---

## Quick Reference

```bash
make up              # prod: networking → infra → monitoring → fpp → email-gateway → photo-gallery → imgproxy
                      # weatherorb, shutterflow, basalt-ui-marketing: `make <app>-up` (the RollHook ones after their first deploy)
make down             # stop everything (reverse order)
make ps               # container status

make backup           # manual Postgres pg_dump → S3 (prod)
make fpp-backup       # manual MariaDB dump → S3 (prod)
make firewall         # show UFW status
# Restoring PROD from S3 has NO make target by design — see docs/disaster-recovery.md
```

Full ENV-aware command reference (dev seeding, per-app up/down, upgrades, cron
seeding, HyperDX targets): `docs/make-targets.md`. Bare `make` prints an
ENV-aware help.

**SSH is Tailscale-only, enforced by UFW — not by sshd's bind address**
(sshd listens on all interfaces by design; see `AGENTS.md` → Quick Reference
for why). Proof: `make firewall`.

**Internal hostnames (container-to-container):**

| Service | Hostname | Port |
|-|-|-|
| PostgreSQL | `postgres` | `5432` |
| MariaDB (FPP) | `mariadb` | `3306` |
| Valkey/Redis | `redis` | `6379` |
| ClickStack OTel (internal, unauthed) | `clickstack` | `4319` |
| ClickStack UI (HyperDX) | `clickstack` | `8080` |

External Docker networks apps join (`proxy`, `postgres-net`, `mariadb-net`,
`valkey-net`, `monitoring-net`): `docs/networks.md`.

---

## Architecture

```
Internet
  │
Cloudflare edge (Tunnel — outbound-only from VPS, zero inbound ports)
  │
cloudflared (compose.networking.yml)
  │
Traefik v3
  ├─ Wildcard TLS via Cloudflare DNS-01 ACME (*.<DOMAIN>)
  ├─ Middleware chain: rate-limit → security-headers
  ├─ Traefik dashboard (DNS-only A record → Tailscale IP, not public)
  ├─ app-1  (network: proxy)
  └─ app-2  (network: proxy)

Internal networks — never exposed publicly:
  postgres-net  ── postgres:5432
  mariadb-net   ── mariadb:3306      (FPP only — see FPP MariaDB exception)
  valkey-net    ── redis:6379          (Valkey 9, hostname aliased to "redis")
  monitoring-net
    ├─ clickstack        all-in-one observability (ClickHouse + OTel + HyperDX UI)
    ├─ host-probe        container metrics, HTTP and ICMP checks → ClickStack
    └─ dozzle            streams container logs → Dozzle hub
  host network (host-agent: host metrics → ClickStack over 127.0.0.1:4319)

Homelab connectivity: Tailscale
  VPS → Dozzle hub (Tailscale IP, no public ports)
  SSH → Tailscale only, UFW-enforced (see Quick Reference above)

Docker API — four socket-proxy instances, never docker.sock: `docs/networks.md`.
```

---

## Stack

RollHook-managed images are named `rollhook.jkrumm.com/<name>`: a `docker push` to RollHook loads them straight into the host's Docker, and nothing pulls them (`...` below).

| Service | Image | Purpose | Update policy |
|-|-|-|-|
| cloudflared | cloudflare/cloudflared | Public ingress via Cloudflare Tunnel | auto |
| socket-proxy | tecnativa/docker-socket-proxy | Read-only Docker API for Traefik | **manual only** (`lts` tag@digest, Watchtower off) |
| traefik | traefik:v3 | Reverse proxy, TLS termination | auto |
| socket-proxy-rollhook | tecnativa/docker-socket-proxy | Write Docker API for RollHook | **manual only** (`lts` tag@digest, Watchtower off) |
| rollhook | ghcr.io/jkrumm/rollhook | Zero-downtime rolling deployments via webhook | auto |
| postgres | postgres:18 | Primary DB — pinned major version | **manual only** |
| valkey | valkey/valkey:9 | Cache + queues — `container_name: redis` | **manual only** |
| mariadb | mariadb:11.4 | FPP-only DB, publicly exposed on 33306 — see FPP MariaDB exception | **manual only** |
| clickstack | clickhouse/clickstack-all-in-one:2.49.0 | Observability — OTel + ClickHouse + HyperDX UI. See [docs/observability.md](docs/observability.md) | **manual only** (pinned, `mem_limit` 6g) |
| host-agent | built from `agent/` (OpenTelemetry Collector 0.165.0) | Host metrics (CPU, memory, load, swap, disk, filesystem, network) into ClickStack; host network namespace. See [docs/observability.md](docs/observability.md) → Host agent | built by `make monitoring-up`, Watchtower off |
| host-probe | same image as host-agent | Container metrics via socket-proxy-monitoring, HTTP checks of the public sites, ICMP | built by `make monitoring-up`, Watchtower off |
| dozzle | amir20/dozzle | Log streaming agent | auto |
| socket-proxy-monitoring | tecnativa/docker-socket-proxy | Read-only Docker API for Dozzle + host-probe | **manual only** (`lts` tag@digest, Watchtower off) |
| socket-proxy-watchtower | tecnativa/docker-socket-proxy | Write Docker API for Watchtower | **manual only** (`lts` tag@digest, Watchtower off) |
| watchtower | nickfedor/watchtower:1.24.0 | Auto-updates containers, ntfy notification on failure | auto |
| umami | ghcr.io/umami-software/umami:3 | Self-hosted analytics at `umami.<DOMAIN>` — see Integrating Umami below | auto |
| photo-gallery | nginx:alpine | Static Astro photo gallery — content rsynced from laptop via photo-flow CLI | auto |
| imgproxy | ghcr.io/imgproxy/imgproxy:v4 | Image CDN — on-the-fly resize/convert over a private B2 bucket. See [docs/image-cdn.md](docs/image-cdn.md) | auto (v4.x) |
| shutterflow-share | `rollhook.jkrumm.com/shutterflow-share` | Shutterflow share server (accounts, albums, share links) at `shutterflow.app` | RollHook |
| shutterflow-imgproxy | ghcr.io/imgproxy/imgproxy:v4.0.20 | Shutterflow's **signed** derivative CDN at `cdn.shutterflow.app` over `shutterflow/prod/derivatives/` | **manual only** (exact pin, Watchtower off) |
| weatherorb-site | nginx:alpine | The one static page at weatherorb.com (`apps/weatherorb/site`) | auto |
| email-gateway | `.../email-gateway` | Bun + Resend — FPP contact-form + analytics + SY Serendipity charter-request emails | RollHook |
| basalt-ui-draw | `.../basalt-ui-draw` | Hosted Draw API behind the draw.basalt-ui.com Worker — Postgres schema `basalt_ui_draw`, scenes under `draw/prod/` | RollHook |
| basalt-ui-marketing | `.../basalt-ui-marketing` | basalt-ui.com marketing/docs site (Astro) | RollHook |
| fpp-server, fpp-analytics, fpp-analytics-updater | `.../fpp-*` | Free Planning Poker backend + analytics — see FPP MariaDB exception | RollHook |
| fpp-api | `.../fpp-api` | Free Planning Poker v9 beta host (API + WebSocket + room app), `next.free-planning-poker.com` — see `docs/fpp-api.md` | RollHook |

---

## Design Decisions

- **Cloudflare Tunnel, zero inbound ports.** cloudflared is outbound-only to the edge. DNS-01 ACME still issues the wildcard cert so cloudflared can verify Traefik's TLS handshake internally.
- **Four socket proxies, no docker.sock mounts.** Traefik and Dozzle/host-probe each get a dedicated read-only proxy; RollHook and Watchtower each get a dedicated `POST=1` proxy on an isolated network — write access never shared.
- **SSH via Tailscale only, enforced by UFW**, not sshd's bind address — see `AGENTS.md` → Quick Reference for the boot-order reason sshd is never rebound.
- **Watchtower over WUD.** Auto-updates everything except Postgres/Valkey/MariaDB/ClickStack and the socket proxies (major version bumps need a deliberate backup first). ntfy topic `updates`, warn level only.
- **`container_name: redis` for Valkey** — every app references `redis:6379` unmodified.
- **1Password for secrets**, zero in the repo (`.env.tpl` is `op://` refs only). Deploy: `op run --env-file=.env.tpl -- docker compose up -d` (or `make up`). Why two runners/templates exist: `docs/secrets-injection.md`.
- **No Terraform.** Single-server setup doesn't justify state management; UFW is the only firewall layer.

---

## Provisioning a Fresh Server

One-time bring-up: `scripts/setup.sh` (user, SSH hardening, UFW, Docker,
networks, cron) → Tailscale (`--ssh`, note the IP, never rebind sshd to it) →
1Password CLI service-account token → verify secrets (below) → `make
networking-up` → `make fpp-cert-sync` → `make infra-up` → `make pg-apply` (from the mini), then `make pg-restart` → `make monitoring-up` → `make up` →
`make fpp-mariadb-setup` → Cloudflare tunnel ingress + DNS via the
`/cloudflare` skill. Full narrated walkthrough, one step at a time, with the
reasoning behind each: [docs/provisioning.md](docs/provisioning.md).

---

## Secrets

1Password vaults: `vps` + `common`. No `.env` file with real values — `.env.tpl` contains only `op://` references. Injection mechanism (two runners, two templates, the mini's headless constraint): `docs/secrets-injection.md`.

**Domain + TLS**

| Variable | Value | How to get |
|-|-|-|
| `DOMAIN` | `example.com` | Your apex domain — wildcard cert covers `*.DOMAIN` |
| `ACME_EMAIL` | `you@example.com` | Email for Let's Encrypt notifications |

All Cloudflare env vars use the unified `CLOUDFLARE_*` prefix (matches the `/cloudflare` skill at `~/.claude/skills/cloudflare/`).

| Variable | Source | Notes |
|-|-|-|
| `CLOUDFLARE_API_TOKEN` | `op://common/cloudflare/DNS_API_TOKEN` | Needs **DNS:Edit** + **Tunnel:Edit** for all zones. Same token as HomeLab. Traefik gets it as `CF_DNS_API_TOKEN` (lego's required name). |
| `CLOUDFLARE_ACCOUNT_ID` | `op://common/cloudflare/ACCOUNT_ID` | Same for all zones/tunnels. |
| `CLOUDFLARE_ZONE_ID` | `op://common/cloudflare/ZONE_ID_JKRUMM_COM` | Zone ID for `jkrumm.com`. Other zones looked up on demand by the `/cloudflare` skill. |
| `CLOUDFLARE_TUNNEL_ID` | `op://vps/cloudflare-tunnel/TUNNEL_ID` | UUID of the **VPS** tunnel (HomeLab has its own). |
| `CLOUDFLARE_TUNNEL_TOKEN` | `op://vps/cloudflare-tunnel/TOKEN` | Zero Trust → Networks → Tunnels → Create tunnel → copy token. |

**PostgreSQL**

| Variable | Value | How to get |
|-|-|-|
| `POSTGRES_USER` | `postgres` | Superuser name (default: `postgres`) |
| `POSTGRES_DB` | `postgres` | Default database name |
| `POSTGRES_PASSWORD` | `<generated>` | Generate: `openssl rand -hex 32` |

Apps create their own users and databases on top of this superuser — schema
model + adding a new app's schema: `docs/postgres-schema-model.md`.

**MariaDB (FPP)**

Single-tenant DB for Free Planning Poker, quarantined in `apps/fpp/` because it's exposed publicly on TCP 33306 (full rationale: `apps/fpp/AGENTS.md`). Vercel connects with `?ssl={"rejectUnauthorized":true}` against `db.free-planning-poker.com`.

| Variable | Value | How to get |
|-|-|-|
| `MARIADB_DB` | `free-planning-poker` | Database name (in 1Password: `vps/config/MARIADB_DB`) |
| `MARIADB_ROOT_PASSWORD` | `<generated>` | Generate: `openssl rand -hex 32` — used by backup/restore/setup scripts |
| `MARIADB_FPP_PASSWORD` | `<generated>` | Generate: `openssl rand -hex 32` — application user (REQUIRE SSL) |
| `UPTIME_KUMA_FPP_BACKUP_PUSH_URL` | `https://...` | Separate Uptime Kuma monitor for the MariaDB backup cron |

**FPP application services** (`apps/fpp/compose.yml` — fpp-server, fpp-analytics, updater, fpp-api)

| Variable | Value | How to get |
|-|-|-|
| `FPP_SERVER_SECRET`, `FPP_ANALYTICS_SECRET_TOKEN` | `<generated>` | `openssl rand -hex 32` — bearer tokens between Vercel and fpp-server/fpp-analytics |
| `FPP_SERVER_SENTRY_DSN`, `FPP_ANALYTICS_SENTRY_DSN` | `https://...@sentry.io/...` | Per-service Sentry DSN |
| `FPP_EMAIL_GATEWAY_SECRET_KEY` | `<secret>` | email-gateway bearer key for fpp-analytics (`op://vps/email-gateway/SECRET_KEY`); the URL is `http://email-gateway:3010` in compose |
| `UPTIME_KUMA_FPP_ANALYTICS_UPDATER_PUSH_URL` | `https://...` | Heartbeat URL for the 10-min sync sidecar (separate Kuma monitor) |
| `FPP_VISITOR_KEY` | `<generated>` | `openssl rand -hex 32` stored as `op://vps/fpp/VISITOR_KEY` — fpp-api's key for its visitor hash; the app refuses to start without it |
| `FACTORY_FEEDBACK_TOKEN` | `<secret>` | Bearer token for the factory door's in-app feedback route (`op://vps/fpp-feedback/token`); fpp-server reads it with `FACTORY_FEEDBACK_URL` (built in compose) |
| `MINI_TAILNET_NAME`, `MINI_TAILSCALE_IP` | `<tailnet-name>`, `<tailscale-ip>` | Read by fpp for the factory feedback door. The mini's tailnet DNS name (no trailing dot) and first tailnet IP, in `op://vps/config/`. From `ssh vps 'tailscale status --json'` → the mini peer's `DNSName` and `TailscaleIPs[0]`. Not secrets; the VPS has no MagicDNS, so compose pins the name to the IP via `extra_hosts` |

**imgproxy (image CDN)**

Serves `img/` in the **same bucket as the backups** — the B2 key MUST be
created with `--name-prefix img/`, read-only, no `deleteFiles`. Full
walkthrough + provisioning + verification: [docs/image-cdn.md](docs/image-cdn.md).

| Variable | Value | How to get |
|-|-|-|
| `IMGPROXY_B2_KEY_ID` | `<key-id>` | `b2 key create --bucket <bucket> --name-prefix img/ imgproxy-read listBuckets,listFiles,readFiles` |
| `IMGPROXY_B2_APP_KEY` | `<secret>` | Shown once at key creation — capture immediately |
| `IMGPROXY_B2_BUCKET` | `<bucket>` | Reused from `op://common/backblaze-s3/BUCKET` |
| `IMGPROXY_B2_ENDPOINT` | `https://...` | Reused from `op://common/backblaze-s3/ENDPOINT` |
| `IMGPROXY_B2_REGION` | `<region>` | Reused from `op://common/backblaze-s3/REGION` |

**shutterflow (share server + CDN)**

All in `op://vps/shutterflow/*` via `apps/shutterflow/.env.tpl` (`make shutterflow-env`); only
`SHUTTERFLOW_DB_PASSWORD` is also in the root `.env.tpl`. Both B2
keys are name-prefix-restricted to `shutterflow/prod/derivatives/` — they cannot reach `img/`,
`backups/` or the desktop's `shutterflow/prod/masters/`. No masters key ever lives here.

| Variable | Value | How to get |
|-|-|-|
| `SHUTTERFLOW_DB_PASSWORD` | `<secret>` | `openssl rand -hex 32` |
| `SHUTTERFLOW_BETTER_AUTH_SECRET` | `<secret>` | `openssl rand -base64 48` |
| `SHUTTERFLOW_IMGPROXY_KEY` / `_SALT` | `<hex>` | `openssl rand -hex 32` each — shared by the share server (signs) and imgproxy (verifies) |
| `SHUTTERFLOW_RESEND_API_KEY` | `<secret>` | Resend `sending_access` key restricted to the `shutterflow.app` domain |
| `SHUTTERFLOW_GOOGLE_CLIENT_ID` / `_SECRET` | `<secret>` | Google Cloud OAuth client (redirect `https://shutterflow.app/api/auth/callback/google`) |
| `SHUTTERFLOW_STORAGE_B2_KEY_ID` / `_APP_KEY` | `<key-id>` / `<secret>` | `b2 key create --bucket <bucket> --name-prefix shutterflow/prod/derivatives/ shutterflow-prod-derivatives-server listBuckets,listFiles,readFiles,writeFiles,deleteFiles` |
| `SHUTTERFLOW_CDN_B2_KEY_ID` / `_APP_KEY` | `<key-id>` / `<secret>` | `b2 key create --bucket <bucket> --name-prefix shutterflow/prod/derivatives/ shutterflow-prod-derivatives-cdn listBuckets,listFiles,readFiles` |
| `SHUTTERFLOW_B2_BUCKET` / `_ENDPOINT` / `_REGION` | | Reused from `op://common/backblaze-s3/*` |
| `SHUTTERFLOW_TRUSTED_PROXIES` | `<cidr>` | Not a secret — `make shutterflow-env` reads the `proxy` network subnet from docker |

**basalt-ui-draw**

All in `op://vps/basalt-ui-draw/*` via `apps/basalt-ui-draw/.env.tpl` (`make basalt-ui-draw-env`); only
`BASALT_UI_DRAW_DB_PASSWORD` is also in the root `.env.tpl`. Fields of the item:

| Field | Value | How to get |
|-|-|-|
| `DB_PASSWORD` | `<secret>` | `secrets-run put <ref> --generate --length 48` |
| `BETTER_AUTH_SECRET` | `<secret>` | generated, as above |
| `EDGE_SECRET` | `<secret>` | generated, as above — the Worker sends it to the origin |
| `ORIGIN_HOST` | `draw-api.<your-domain>` | the API's origin hostname |
| `SIGNUP_ALLOWLIST` | `<github-logins>` | GitHub logins allowed to sign up while `SIGNUP_MODE` is `allowlist`; ignored while it is `open` (the setting in `apps/basalt-ui-draw/compose.yml`) |
| `GITHUB_CLIENT_ID` / `GITHUB_CLIENT_SECRET` | `<secret>` | GitHub OAuth app, callback `https://draw.basalt-ui.com/api/auth/callback/github` |
| `B2_KEY_ID` / `B2_APP_KEY` | `<key-id>` / `<secret>` | `b2 key create --bucket <bucket> --name-prefix draw/prod/ basalt-ui-draw-prod listBuckets,listFiles,readFiles,writeFiles,deleteFiles` |
| `B2_BUCKET` / `B2_ENDPOINT` / `B2_REGION` | | Reused from `op://common/backblaze-s3/*` |

`BASALT_UI_DRAW_TRUSTED_PROXIES` is not a secret: `make basalt-ui-draw-env` reads the `proxy` network subnet from docker.

**Object retention (`draw/prod/`):** a deleted scene stays in B2 as a hidden version until a lifecycle rule deletes it. The rule on prefix `draw/prod/` deletes hidden versions 3 days after they are hidden (`daysFromHidingToDeleting: 3`, `daysFromUploadingToHiding: null`). B2 replaces the whole rule list on update, so read `b2 bucket get` first and keep the rules for `backups/vps/` and `img/`. Only the account master key can set it (`docs/image-cdn.md` → Provisioning the B2 keys); the apply command is in the owner's errand, not in automation. The daily copy under `backups/vps/draw-objects/` keeps deleted scenes for 14 days (see Backups).

**Backups (S3-compatible object storage)**

| Variable | Value | How to get |
|-|-|-|
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | `<key>`/`<secret>` | Object storage provider credential |
| `AWS_S3_BUCKET`, `AWS_S3_ENDPOINT` | `<bucket>`/`https://...` | Bucket name + S3-compatible endpoint URL |
| `UPTIME_KUMA_PUSH_URL` | `https://...` | Uptime Kuma → Add monitor → Push type → copy URL |
| `UPTIME_KUMA_EMAIL_GATEWAY_BACKUP_PUSH_URL` | `https://...` | Uptime Kuma push monitor for the mail-store backup cron |
| `UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL` | `https://...` | Uptime Kuma push monitor for the drawing-object copy cron |

**Cron env seeding**

High-frequency cron jobs must not call `op` per run (1Password rate-limits —
this is how the pg-health monitor died). `make cron-env-seed` seeds their env
once into `/etc/vps/<job>.env` (chmod 600) from `cron/<job>.env.tpl`; re-run
it after rotating any referenced secret.

| Variable | Value | How to get |
|-|-|-|
| `UPTIME_KUMA_POSTGRES_PUSH_URL` | `https://...` | Uptime Kuma push monitor for the per-minute Postgres liveness check. Seeded into `/etc/vps/pg-health.env`. |

**Watchtower + Monitoring**

| Variable | Value | How to get |
|-|-|-|
| `NTFY_TOKEN` | `tk_...` | `op read "op://common/ntfy/TOKEN" --account tkrumm` — one token for every ntfy publisher: Watchtower and RollHook (topic `updates`), the HyperDX webhook (topic `alerts`). |
| `EXPRESS_SESSION_SECRET` | `<generated>` | Generate: `openssl rand -hex 32` — HyperDX session encryption |
| `ARGO_RO_PASSWORD_SHA256` | `<sha256-hex>` | sha256 of the `ARGO_RO_PASSWORD` field next to it (what Argo connects with). ClickHouse read-only user `argo_ro`; both fields are written together, see `docs/observability.md` → Dashboard read access. |
| `HYPERDX_API_KEY` | `<ingestion-key>` | HyperDX UI → Team Settings → API Keys → Ingestion API Key. No longer required by Traefik — browser SDKs still embed it (`op://vps/argo/HYPERDX_API_KEY_PROD`). See `docs/observability.md`. |

**RollHook**

| Variable | Value | How to get |
|-|-|-|
| `ROLLHOOK_SECRET` | `<generated>` | `vps/rollhook/SECRET`. Signs every access token; rotating it revokes them all. |
| `ROLLHOOK_PUSH_TOKEN` | `<token>` | `vps/rollhook/PUSH_TOKEN`: `docker exec rollhook rollhook token create --scope push --name vps-push`. The password of a `docker push` to RollHook (`docker login rollhook.jkrumm.com -u rollhook`); RollHook serves no images back, so nobody can `docker pull` from it. |
| `NTFY_URL` | `https://ntfy.<your-domain>/updates` | Deploy success/failure as a native ntfy message, authenticated with `NTFY_TOKEN`. |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://clickstack:4319` | Unauthed OTLP HTTP on the docker bridge — RollHook is on `monitoring-net`. |
| `OTEL_RESOURCE_ATTRIBUTES` | `service.namespace=rollhook,deployment.environment.name=prod` | Resource attributes on every signal; the environment tag is `deployment.environment.name`. RollHook 1.29.0 dropped `DEPLOY_ENVIRONMENT`. |

---

## Adding an App

Minimal `apps/<name>/compose.yml` in this repo (RollHook reads it from the VPS checkout):

```yaml
networks:
  proxy:
    external: true
  postgres-net:   # omit if app doesn't use Postgres
    external: true
  monitoring-net: # include to reach clickstack by hostname
    external: true

services:
  myapp:
    image: ${IMAGE_TAG:-ghcr.io/jkrumm/myapp:latest}
    # NO container_name — RollHook must scale to 2 instances during rollout
    # NO ports — Traefik routes via Docker DNS; ports prevent scaling
    healthcheck:
      test: [CMD, curl, -f, http://localhost:3000/health]
      interval: 5s
      timeout: 5s
      start_period: 10s
      retries: 5
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.myapp.rule=Host(`app.<DOMAIN>`)"
      - "traefik.http.routers.myapp.entrypoints=websecure"
      - "traefik.http.routers.myapp.tls.certresolver=letsencrypt"
      - "traefik.http.services.myapp.loadbalancer.server.port=3000"
      - "traefik.http.routers.myapp.middlewares=rate-limit@file,security-headers@file"
      # Active health check — Traefik stops routing to a draining instance immediately
      - "traefik.http.services.myapp.loadbalancer.healthcheck.path=/health"
      - "traefik.http.services.myapp.loadbalancer.healthcheck.interval=5s"
    networks: [proxy, postgres-net, monitoring-net]
    security_opt: [no-new-privileges:true]
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
    environment:
      # Shared cluster: append ?schema=<app>. Keep the migration journal in the
      # app's own schema too (see `docs/postgres-schema-model.md`).
      DATABASE_URL: postgresql://<user>:<pass>@postgres:5432/<db>?schema=<app>
      REDIS_URL: redis://redis:6379
      OTEL_EXPORTER_OTLP_ENDPOINT: http://clickstack:4319
```

First deploy, no bootstrap image: for an app here, commit `apps/<name>/compose.yml`, run `make <name>-env` if it has secrets, push `master`, `git pull` on the VPS, then push the first `:latest` image (`docker login rollhook.<DOMAIN> -u rollhook` with `ROLLHOOK_PUSH_TOKEN`, `docker push`; the app's compose header names what to build) and run `rollhook deploy <image> --wait`. Later deploys come from the app repo's CI.

Hard constraints for RollHook-managed apps (no `ports:`, no `container_name:`,
graceful SIGTERM, …): `AGENTS.md` → RollHook.

---

## Backups

Five daily backups, all go to the same `jkrumm` B2 bucket under `backups/vps/`. Retention (14-day hide → delete) enforced by a B2 lifecycle rule on the `backups/vps/` prefix — append-only key, no client-side pruning.

| Cron | Time | Script | S3 path | Kuma var |
|-|-|-|-|-|
| `/etc/cron.d/pg-backup` | 03:00 | `scripts/backup-pg.sh` | `backups/vps/postgres/` | `UPTIME_KUMA_PUSH_URL` |
| `/etc/cron.d/fpp-mariadb-backup` | 03:30 | `apps/fpp/scripts/backup-mariadb.sh` | `backups/vps/mariadb/` | `UPTIME_KUMA_FPP_BACKUP_PUSH_URL` |
| `/etc/cron.d/email-gateway-backup` | 03:45 | `scripts/backup-email-gateway.sh` (SQLite `.backup` of `mail.sqlite`, and of the old `email-gateway.sqlite` while it exists) | `backups/vps/email-gateway/` | `UPTIME_KUMA_EMAIL_GATEWAY_BACKUP_PUSH_URL` |
| `/etc/cron.d/draw-objects-backup` | 03:50 | `scripts/backup-draw-objects.sh` (server-side copy of `draw/prod/`, same bucket) | `backups/vps/draw-objects/` | `UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL` |
| `/etc/cron.d/key-broker-state-backup` | 03:55 | `scripts/backup-key-broker-state.sh` (tar of the `shutterflow-key-broker-state` volume: the broker's purge ledger) | `backups/vps/key-broker-state/` | `UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL` (unset: the run is not monitored) |
| `/etc/cron.d/pg-health` | every minute | `scripts/health-pg.sh` | n/a (liveness) | `UPTIME_KUMA_POSTGRES_PUSH_URL` |
| `/etc/cron.d/docker-prune` | daily 04:30 / 04:35 / 04:40 / 04:45 / 05:00, plus every 15 min | `scripts/prune-images.sh --older-than 48` (unused images, RollHook's kept) + `builder prune -af --max-used-space 3GB` (prod, never volumes); the runners' daemon pruned with a 3 GB cache cap; `scripts/gh-runner-clean.sh`; `scripts/exp-sweep.sh`; `scripts/disk_budget.py`; `scripts/disk-pressure.sh` (acts only at ≥ 82 % disk use) — budget table in `docs/disk.md` | n/a (hygiene) | — |
| `/etc/cron.d/disk-watch` | every 15 min | `scripts/disk-watch.sh` — ntfy `alerts` at >= 80 % of `/` bytes or inodes (env `/etc/vps/disk-watch.env`, `make cron-env-seed`) | n/a (alert) | — |

Manual triggers: `make backup` (Postgres), `make fpp-backup` (MariaDB). Pg and MariaDB dumps are verified before the Kuma ping. A push is tried three times (`scripts/lib-backup.sh`); restore steps: `docs/disaster-recovery.md`.

**Not backed up:** `rollhook-data` (deploy history, rebuilt by re-running CI). Postgres roles/globals come from `make pg-apply` (`config/postgres/cluster.yaml`).
Restoring PROD from S3 has **no make target by design** — gated, human-only DR
tools only (`scripts/restore-pg.sh`, `apps/fpp/scripts/restore-mariadb.sh`),
full procedure in `docs/disaster-recovery.md`. Dev seeding/DR-drill targets
(`restore-local`, `pg-sync-schema`, `fpp-restore-local`,
`fpp-sync-from-prod`, `db-counts`): `docs/make-targets.md`. App repos
delegate to these rather than re-implementing — e.g. `free-planning-poker`
calls `make -C ../vps fpp-sync-from-prod`.

**Verifying a restore/sync is faithful.** `make db-counts` prints stable-sorted
`schema|table|rows` for both DBs — diff a `pg-sync-schema` capture against a
`restore-local` capture: Postgres should match exactly, MariaDB only by a
small positive delta on hot tables (live writes since the backup). Don't
trust the sync/restore scripts' own summaries — only `db-counts` runs a real
`COUNT(*)`.

---

## Upgrading Postgres, Valkey or MariaDB

All three (and ClickStack, pinned `2.49.0`) are excluded from Watchtower auto-updates, and a restart alone does not
help — Docker reuses the image already on disk. They only move when `make
infra-upgrade` / `make fpp-mariadb-upgrade` runs (`AGENTS.md` → Upgrade
Procedures), so check them periodically (`/audit` phase 8). A ClickStack bump follows `docs/clickstack-upgrade.md`.

Both targets name their services explicitly rather than recreating the whole
file — load-bearing for MariaDB, since `apps/fpp/compose.yml` also holds the
RollHook-managed `fpp-server` and `fpp-analytics`, and an unscoped `up -d`
would recreate them off `:latest`, undoing the last deploy.

The Mac mini's Postgres is one Homebrew server (declared in dotfiles, not in `compose.dev.yml`),
a maintained instance with its own backup, restore drill and health probe:
[docs/mini-postgres.md](docs/mini-postgres.md).

**Postgres major upgrade (e.g., 18 → 19):** Dump with current version, update image tag in `compose.infra.yml`, restore into new container via the gated `scripts/restore-pg.sh` (see `docs/disaster-recovery.md`). Always backup first.

---

## Local Database Access

Postgres has no host port — access is over an SSH tunnel via Tailscale. DataGrip setup + psql one-liner: [docs/database-access.md](docs/database-access.md).

---

## Integrating Umami on a New Website

Embed snippet, the `/p.js` rename rationale, and the same-origin proxying
workaround for Brave Shields: [docs/umami-integration.md](docs/umami-integration.md).

---

## Monitoring

All dashboards are Tailscale-only — no public routes.

| Tool | Access | What it shows |
|-|-|-|
| Dozzle | homelab Dozzle hub | Live container logs |
| HyperDX (ClickStack) | `https://hyperdx.<DOMAIN>` (tailscale-only) | Traces, metrics, logs; host and container metrics on `Infra — Hosts` |
| Watchtower | ntfy `updates` (warn level) | Container update failures |
| RollHook | ntfy `updates` | Deploy success/failure |
| RollHook | HyperDX (ClickStack) | OTLP deploy markers, `service.name=rollhook` |
| Traefik | `https://traefik.<DOMAIN>` | Router/service map, cert status |

Traefik dashboard is publicly DNS-resolvable but reachable only via a DNS-only
A record to the Tailscale IP (CGNAT — unreachable from the public internet).
There is no IP-allowlist middleware; Docker NAT would defeat one. Details:
`docs/networks.md`.
