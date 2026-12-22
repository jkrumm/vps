# FPP-scoped env template — materialized via `op inject` to apps/fpp/.env
# so RollHook's `docker compose up --scale` (which doesn't go through `op run`)
# can resolve ${VAR} interpolations in apps/fpp/compose.yml.
#
# Refresh after rotating any secret:
#   make fpp-env
#
# The resulting apps/fpp/.env is gitignored, 0640 owner:ROLLHOOK_GID (RollHook re-runs compose and must read it), and lives on VPS only.

DOMAIN=op://vps/config/DOMAIN

MARIADB_DB=op://vps/config/MARIADB_DB
POSTGRES_DB=op://vps/config/POSTGRES_DB
FPP_DB_PASSWORD=op://vps/fpp/DB_PASSWORD
FPP_VISITOR_KEY=op://vps/fpp/VISITOR_KEY
MARIADB_ROOT_PASSWORD=op://vps/mariadb/ROOT_PASSWORD
MARIADB_FPP_PASSWORD=op://vps/mariadb/FPP_PASSWORD

FPP_SERVER_SECRET=op://vps/fpp/SERVER_SECRET
FPP_SERVER_SENTRY_DSN=op://vps/fpp/SERVER_SENTRY_DSN
FPP_ANALYTICS_SECRET_TOKEN=op://vps/fpp/ANALYTICS_SECRET_TOKEN
FPP_ANALYTICS_SENTRY_DSN=op://vps/fpp/ANALYTICS_SENTRY_DSN
FPP_EMAIL_GATEWAY_SECRET_KEY=op://vps/email-gateway/SECRET_KEY

# Umami read access for fpp-api (statistics job): the common URL and a view-only user's key, as in the root .env.tpl.
UMAMI_URL=op://common/umami/URL
UMAMI_API_KEY=op://vps/umami/READ_API_KEY

UPTIME_KUMA_FPP_ANALYTICS_UPDATER_PUSH_URL=op://vps/config/UPTIME_KUMA_FPP_ANALYTICS_UPDATER_PUSH_URL

FACTORY_FEEDBACK_TOKEN=op://vps/fpp-feedback/token
MINI_TAILNET_NAME=op://vps/config/MINI_TAILNET_NAME
MINI_TAILSCALE_IP=op://vps/config/MINI_TAILSCALE_IP
