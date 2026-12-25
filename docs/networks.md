# Networks and traffic routing

External networks (pre-created by `setup.sh`, referenced as `external: true`):

| Network | Purpose | Who connects |
|-|-|-|
| `proxy` | Traefik routing | Traefik, all apps |
| `postgres-net` | Postgres access | Postgres, apps needing DB |
| `mariadb-net` | FPP MariaDB access | MariaDB, FPP services, backup container |
| `valkey-net` | Valkey/Redis access | Valkey, apps needing cache |
| `monitoring-net` | Observability bus | ClickStack, Dozzle, host-probe, apps sending OTel |

Internal networks (created by Docker Compose, not external):

| Network | Purpose |
|-|-|
| `socket-proxy-net` | Traefik → socket-proxy (read-only, POST=0) |
| `socket-proxy-rollhook-net` | RollHook → socket-proxy-rollhook (POST=1, write access) |
| `socket-proxy-watchtower-net` | Watchtower → socket-proxy-watchtower (POST=1, write access) |
| `socket-proxy-monitoring-net` | Dozzle + host-probe → socket-proxy-monitoring (read-only, LOGS+STATS) |

The four socket-proxy networks have no address on the host, so a socket proxy answers only the
containers on its own network. They run in Docker's `isolated` gateway mode, which needs
`internal: true`, so keep both.

**Traffic routing model:**

| Traffic type | Path |
|-|-|
| Public apps + RollHook | Internet → Cloudflare edge → cloudflared (outbound) → Traefik → service |
| Traefik dashboard | DNS-only A → Tailscale IP → Traefik (CGNAT unreachable from internet) |
| OTel data from apps | app → clickstack:4319, unauthed (via monitoring-net) |
| HyperDX UI | DNS-only A → Tailscale IP → Traefik → clickstack:8080 (CGNAT unreachable from internet) |
| email-gateway public paths (`email-gateway.DOMAIN`) | Cloudflare → cloudflared → Traefik → email-gateway; only the paths in its router rule, every other path is Traefik's 404. `/jkrumm-contact` has its own router, a per-client limit (`contact-rate-limit`) and one over all callers (`contact-rate-limit-total`) |
| email-gateway sends from VPS apps (fpp-api, fpp-analytics, shutterflow-share) | app → `http://email-gateway:3010` (shared `proxy` / `monitoring-net`), bypasses Traefik |
| email-gateway mail UI (`/app`, `/api`, `/mcp`) | DNS-only A (`mail.DOMAIN`) → Tailscale IP → Traefik → email-gateway, `MAIL_HOST` gate (public host 404s these paths) |
| OTel from browsers | Cloudflare → Traefik → clickstack:4318 (public, otel.DOMAIN) |
| Postgres / Valkey | Internal Docker networks, no published port. A process on the host can still reach a bridge address; CI jobs are refused it (`docs/gh-runner.md` → Security model) |

**Key gotchas:**

- `traefik.yml` static config does NOT support `${ENV_VAR}`. Workarounds: ACME
  email via `TRAEFIK_CERTIFICATESRESOLVERS_LETSENCRYPT_ACME_EMAIL` env var on
  the container; wildcard cert domains via `tls.domains` labels (Compose DOES
  substitute `${DOMAIN}` in labels).
- **No `ipAllowList` on the dashboard/HyperDX routers.** Their access control is
  DNS: a grey-cloud A record to the Tailscale IP (CGNAT, unreachable from the
  internet). `ipAllowList` only sees a real client IP if the request reaches
  Traefik with its source address intact. Through cloudflared every request
  arrives from a container address, so a router that wants it as an allowlist
  (a tunnel request fails it) relies on the `:443` publish keeping tailnet
  source addresses. No router uses one today. Unverified live: confirm with a
  tailnet request before building on it.
- **A new public email-gateway route needs a `Path(...)` in its router rule** (`apps/email-gateway/compose.yml`), or the internet gets a 404. The public door is for outside callers only: `/health` (Uptime Kuma), `/webhooks/ses` (SNS), `/jkrumm-contact` (the static site), `/sy-serendipity` and `/sy-serendipity/requests` (Netlify), `/fpp` (free-planning-poker v1 on Vercel; remove it once v1 stops sending). A VPS caller uses `http://email-gateway:3010`. It skips Traefik's active health check, so a send during an email-gateway rollout can hit the draining container; the caller reports a failure the user retries.
- **The mail host (`mail.DOMAIN`) is tailnet-only by its DNS record alone.** The tunnel wildcard `*.DOMAIN` reaches `traefik:443` inside Docker, so a proxied (orange-cloud) record for `mail.DOMAIN` would hand Traefik the request and expose the mail router's `/app`, `/api` and `/mcp`. Keep that record DNS-only.
