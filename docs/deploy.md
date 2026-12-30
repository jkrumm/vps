# Deploy — the no-`APP` flow and the path map

With no `APP`, `make deploy` drives the same flow off the diff: it reads the last
deployed SHA from the gitignored `.deploy-sha` (seeding it with `HEAD` and
deploying nothing on the first run), maps every file changed since to its app
(`apps/<name>/**` → that app) or shared stack (`traefik/`,
`compose.networking.yml` → `networking`; `compose.infra.yml` → `infra`;
`compose.monitoring.yml` → `monitoring`, plus the tokens below), runs each affected
target, and records the new `HEAD` plus the app list in `.deploy-sha` /
`.deploy-apps` (both gitignored). A diff touching no app or stack prints
`nothing to deploy` and exits 0. A recorded commit git cannot diff against `HEAD`
fails the deploy and keeps the baseline: deploy with `APP=`, or remove
`.deploy-sha` to seed it again.

| Changed path | Token | Action |
|-|-|-|
| `apps/<name>/**` | app | `deploy APP=<name>` |
| `scripts/factory-leads.sh` | `factory-leads` | `make factory-leads` (the lead room: walls, slice, folders, boot unit's copy) |
| `apps/fpp/fail2ban/**` | `fail2ban` | `make fail2ban-install` (install filter + jail, reload) |
| `compose.networking.yml` / `compose.infra.yml` / `compose.monitoring.yml` | stack | `networking-up` / `infra-up` / `monitoring-up` |
| `traefik/dynamic/**` | `traefik-dynamic` | `make traefik-sync` (run first by every `make deploy`; hot reload, no restart) |
| `traefik/traefik.yml` | `traefik-conf` | `make traefik-recreate` (bind-mounted, `up -d` would keep the old config) |
| `clickstack/**` | `clickstack-conf` | `make clickstack-recreate` |
| `cron/*` (not `*.env.tpl`) | `cron` | `make cron-install` (to `/etc/cron.d`) |
| `agent/config/**` | `host-agent-conf` | `make host-agent-recreate` |
| `agent/**` (the rest) | `monitoring` | `monitoring-up` |
| `observability/**` | `hyperdx` | hint only: run `make hyperdx-apply ENV=prod` — deploy never applies dashboards/alerts |

Traefik watches `traefik/live/` (gitignored), never the checkout: a `git pull` alone changes no routing. `traefik-sync` replaces each file by rename, because git unlinks before it writes and Traefik would reload without the file's middlewares. `cron/*.env.tpl` needs `make cron-env-seed`. Infra tokens have no probe: `make verify` skips them, and when the last deploy recorded no app it probes every known app.

## RollHook apps: the stack lock

Every RollHook rollout holds an exclusive `flock` on `.rollhook.lock` beside the stack's compose file, from before it lists containers until its cleanup is done. Every RollHook app's `<app>-up` holds the same lock across the image pin and the `up`: it waits for a running rollout (refuses after 300 s, `ROLLHOOK_WAIT_S`), and a deploy that arrives meanwhile waits for it and then runs, or fails with `timeout` if its job deadline passes first. The files are committed, one per stack directory; RollHook (uid 999) only reads them, and without the file it locks nothing, so the target refuses. The lock is per stack, not per service, and other deploys queue behind a waiting one. A changed lock file deploys nothing.

## make verify and make version

`make verify APP=<name>` probes one app and exits non-zero if it is not live and
healthy. Public endpoints are `curl -fsS`'d directly; apps reached only over
Tailscale (or behind auth) are checked by their container healthcheck over SSH —
no secrets or DNS lookup needed. `make logs APP=<name>` prints a bounded 200-line
tail and exits (no `-f`). With no `APP`, `make verify` re-verifies every app
recorded in `.deploy-apps` by the last `make deploy` and exits non-zero if any is
unhealthy; infra entries (which have no app health check) are skipped. When no
deploy is recorded (`.deploy-apps` missing or empty, e.g. the last deploy touched
no app), it verifies every known app's live state instead of exiting 0.

`make version` prints the VPS checkout's `HEAD` (one line, read-only); the factory
compares it with a shipped commit. `project.yaml` declares the factory manifest:
`deploy.mode make`, target `vps` verified by `make verify`, ships by push.

## App health URLs and Kuma monitors

What `make verify` probes per app, and the Kuma monitor that watches it:

| App | Health URL | Kuma monitor |
|-|-|-|
| basalt-ui-draw | container healthcheck over SSH (no public probe: the public URL goes through the Worker); skipped until RollHook's first deploy | — |
| basalt-ui-marketing | `https://basalt-ui.com/` | — |
| email-gateway | `https://email-gateway.<your-domain>/health` | `EmailGateway - HTTP` |
| fpp | `https://server.free-planning-poker.com/health` · `https://analytics.free-planning-poker.com/health` · beta `https://next.free-planning-poker.com/api/health` | `FPP - Server - HTTP` · `FPP - Analytics - HTTP` |
| imgproxy | `https://img.<your-domain>/rs:fit:100/misc/monitor-probe.jpg` | `ImageCDN - HTTP` · `ImageCDN Origin - HTTP` |
| photo-gallery | `https://photos.<your-domain>/` | `Photos - HTTP` |
| shutterflow | `https://shutterflow.app/health` | — |
| weatherorb | `https://weatherorb.com/` | `WeatherOrb - HTTP` |

## Shared-stack Kuma monitors

The shared stacks have their own Kuma monitors: `traefik.<your-domain>` →
`Traefik - HTTP`, `rollhook.<your-domain>/ready` → `RollHook - Ready - HTTP`,
`hyperdx.<your-domain>` → `HyperDX - HTTP`, `umami.<your-domain>/api/heartbeat`
→ `Umami - HTTP`, plus the Postgres liveness/backup and FPP DB/readmodel push
monitors. `<your-domain>` stands for the apex in `DOMAIN`; the monitors
themselves live in the homelab repo. For a public service the edge probe can stay
green through an origin outage (Cloudflare edge cache) — `imgproxy` is the
clearest case: the `ImageCDN Origin` monitor is the one that proves a real B2
fetch.
