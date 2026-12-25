# VPS .env.tpl — secrets and config via 1Password
# Usage: op run --env-file=.env.tpl -- docker compose up -d

# --- Cloudflare ---
# Token + account + primary zone ID live in `common` — shared with HomeLab.
# Tunnel token + tunnel ID are per-server (HomeLab and VPS run separate tunnels).
# Variable names match the unified /cloudflare skill (~/SourceRoot/.claude/skills/cloudflare/).
# DNS_API_TOKEN (dashboard: dns-acme) = Zone.DNS only — Traefik/Caddy ACME DNS-01.
# MANAGE_API_TOKEN (dashboard: cf-manage) = DNS + Tunnel + Cache Rules — /cloudflare skill only.
CLOUDFLARE_API_TOKEN=op://common/cloudflare/DNS_API_TOKEN
CLOUDFLARE_MANAGE_TOKEN=op://common/cloudflare/MANAGE_API_TOKEN
CLOUDFLARE_ACCOUNT_ID=op://common/cloudflare/ACCOUNT_ID
CLOUDFLARE_ZONE_ID=op://common/cloudflare/ZONE_ID_JKRUMM_COM
CLOUDFLARE_TUNNEL_ID=op://vps/cloudflare-tunnel/TUNNEL_ID
CLOUDFLARE_TUNNEL_TOKEN=op://vps/cloudflare-tunnel/TOKEN

# --- Postgres ---
POSTGRES_DB=op://vps/config/POSTGRES_DB
POSTGRES_USER=op://vps/config/POSTGRES_USER
POSTGRES_PASSWORD=op://vps/postgres/PASSWORD

# --- MariaDB (FPP — exposed on :33306 for Vercel, see apps/fpp/) ---
MARIADB_DB=op://vps/config/MARIADB_DB
MARIADB_ROOT_PASSWORD=op://vps/mariadb/ROOT_PASSWORD
MARIADB_FPP_PASSWORD=op://vps/mariadb/FPP_PASSWORD

# --- FPP services (apps/fpp/compose.yml — fpp-server, fpp-analytics, updater) ---
# Items to create in 1Password before first `make fpp-up`. Paths chosen to keep
# fpp-* secrets co-located in op://vps/fpp/.
FPP_SERVER_SECRET=op://vps/fpp/SERVER_SECRET
FPP_SERVER_SENTRY_DSN=op://vps/fpp/SERVER_SENTRY_DSN
FPP_ANALYTICS_SECRET_TOKEN=op://vps/fpp/ANALYTICS_SECRET_TOKEN
FPP_ANALYTICS_SENTRY_DSN=op://vps/fpp/ANALYTICS_SENTRY_DSN
FPP_EMAIL_GATEWAY_SECRET_KEY=op://vps/email-gateway/SECRET_KEY
UPTIME_KUMA_FPP_ANALYTICS_UPDATER_PUSH_URL=op://vps/config/UPTIME_KUMA_FPP_ANALYTICS_UPDATER_PUSH_URL
# In-app feedback → factory door on the mini (tailnet). The VPS has no MagicDNS, so
# fpp-server pins the mini's tailnet name to its tailnet IP via extra_hosts.
FACTORY_FEEDBACK_TOKEN=op://vps/fpp-feedback/token
MINI_TAILNET_NAME=op://vps/config/MINI_TAILNET_NAME
MINI_TAILSCALE_IP=op://vps/config/MINI_TAILSCALE_IP

# --- Umami read access for fpp-api (statistics job): the common URL, the view-only user's key ---
UMAMI_URL=op://common/umami/URL
UMAMI_API_KEY=op://vps/umami/READ_API_KEY

# --- Services ---
UMAMI_DB_PASSWORD=op://vps/umami/DB_PASSWORD
UMAMI_APP_SECRET=op://vps/umami/APP_SECRET
ARGO_DB_PASSWORD=op://vps/argo/DB_PASSWORD
BASALT_UI_PLAYGROUND_DB_PASSWORD=op://vps/basalt-ui-playground/DB_PASSWORD
BASALT_UI_DRAW_DB_PASSWORD=op://vps/basalt-ui-draw/DB_PASSWORD
SHUTTERFLOW_DB_PASSWORD=op://vps/shutterflow/DB_PASSWORD
FPP_DB_PASSWORD=op://vps/fpp/DB_PASSWORD
FPP_VISITOR_KEY=op://vps/fpp/VISITOR_KEY
ROLLHOOK_SECRET=op://vps/rollhook/SECRET
ROLLHOOK_PUSH_TOKEN=op://vps/rollhook/PUSH_TOKEN
EXPRESS_SESSION_SECRET=op://vps/clickstack/EXPRESS_SESSION_SECRET
# Read-only ClickHouse user for Argo's dashboards: ARGO_RO_PASSWORD is what Argo uses, the SHA256 of the same value
# is what ClickHouse checks (clickstack/argo-ro-user.xml). Both written together, docs/observability.md → Dashboard read access.
ARGO_RO_PASSWORD_SHA256=op://vps/clickstack/ARGO_RO_PASSWORD_SHA256
# HyperDX ingestion key (public by design, same value browser bundles embed). Nothing
# here sends it: Traefik and every VPS service use the unauthed :4319 receiver. Kept for
# the cross-host / browser tier (op://vps/argo/HYPERDX_API_KEY_PROD, README → Secrets).
HYPERDX_API_KEY=op://vps/argo/HYPERDX_API_KEY_PROD

# --- imgproxy (apps/imgproxy/compose.yml — image CDN over the img/ prefix) ---
# Shares the existing object-storage bucket with the backups below, so the key
# MUST be namePrefix-restricted to img/ — that restriction is enforced by B2
# server-side and is what keeps imgproxy away from backups/. Read-only.
# Bucket coordinates are reused from the shared `common` item.
IMGPROXY_B2_KEY_ID=op://vps/imgproxy/B2_KEY_ID
IMGPROXY_B2_APP_KEY=op://vps/imgproxy/B2_APP_KEY
IMGPROXY_B2_BUCKET=op://common/backblaze-s3/BUCKET
IMGPROXY_B2_ENDPOINT=op://common/backblaze-s3/ENDPOINT
IMGPROXY_B2_REGION=op://common/backblaze-s3/REGION

# --- Notifications ---
# ntfy access token — one token for every publisher. Watchtower and RollHook post to
# topic `updates`; the HyperDX webhook (scripts/hyperdx-webhook-setup.sh) to `alerts`.
NTFY_TOKEN=op://common/ntfy/TOKEN

# --- Backups ---
AWS_ACCESS_KEY_ID=op://common/backblaze-s3/ACCESS_KEY_ID
AWS_SECRET_ACCESS_KEY=op://common/backblaze-s3/SECRET_ACCESS_KEY
AWS_S3_BUCKET=op://common/backblaze-s3/BUCKET
AWS_S3_ENDPOINT=op://common/backblaze-s3/ENDPOINT

# --- Monitoring ---
UPTIME_KUMA_PUSH_URL=op://vps/config/UPTIME_KUMA_PUSH_URL
UPTIME_KUMA_FPP_BACKUP_PUSH_URL=op://vps/config/UPTIME_KUMA_FPP_BACKUP_PUSH_URL
UPTIME_KUMA_POSTGRES_PUSH_URL=op://vps/config/UPTIME_KUMA_POSTGRES_PUSH_URL
UPTIME_KUMA_EMAIL_GATEWAY_BACKUP_PUSH_URL=op://vps/config/UPTIME_KUMA_EMAIL_GATEWAY_BACKUP_PUSH_URL
UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL=op://vps/config/UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL

# --- Network config ---
VPS_TAILSCALE_IP=op://vps/config/VPS_TAILSCALE_IP
DOMAIN=op://vps/config/DOMAIN
ACME_EMAIL=op://vps/config/ACME_EMAIL
