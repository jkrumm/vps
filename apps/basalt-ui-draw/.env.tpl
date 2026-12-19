# basalt-ui-draw scoped env template — materialized via `op inject` to
# apps/basalt-ui-draw/.env so RollHook's `docker compose up --scale` (which
# doesn't go through `op run`) can resolve ${VAR} interpolations in
# apps/basalt-ui-draw/compose.yml.
#
# Refresh after rotating any secret:
#   make basalt-ui-draw-env
#
# The resulting apps/basalt-ui-draw/.env is gitignored, 0640 owner:ROLLHOOK_GID,
# and lives on the VPS only. The make target also appends
# BASALT_UI_DRAW_TRUSTED_PROXIES (the `proxy` network CIDR).

DOMAIN=op://vps/config/DOMAIN
POSTGRES_DB=op://vps/config/POSTGRES_DB

BASALT_UI_DRAW_DB_PASSWORD=op://vps/basalt-ui-draw/DB_PASSWORD
BASALT_UI_DRAW_BETTER_AUTH_SECRET=op://vps/basalt-ui-draw/BETTER_AUTH_SECRET
# Shared with the Cloudflare Worker that proxies /api/*.
BASALT_UI_DRAW_EDGE_SECRET=op://vps/basalt-ui-draw/EDGE_SECRET
# The origin host of the API (draw-api.<domain>), the Traefik router's Host rule.
BASALT_UI_DRAW_ORIGIN_HOST=op://vps/basalt-ui-draw/ORIGIN_HOST

# GitHub OAuth app (sign-in) and the logins allowed to sign up.
BASALT_UI_DRAW_GITHUB_CLIENT_ID=op://vps/basalt-ui-draw/GITHUB_CLIENT_ID
BASALT_UI_DRAW_GITHUB_CLIENT_SECRET=op://vps/basalt-ui-draw/GITHUB_CLIENT_SECRET
BASALT_UI_DRAW_SIGNUP_ALLOWLIST=op://vps/basalt-ui-draw/SIGNUP_ALLOWLIST

# The one bucket (same as the backups and img/); the key is locked to name prefix draw/prod/.
BASALT_UI_DRAW_B2_KEY_ID=op://vps/basalt-ui-draw/B2_KEY_ID
BASALT_UI_DRAW_B2_APP_KEY=op://vps/basalt-ui-draw/B2_APP_KEY
BASALT_UI_DRAW_B2_BUCKET=op://vps/basalt-ui-draw/B2_BUCKET
BASALT_UI_DRAW_B2_ENDPOINT=op://vps/basalt-ui-draw/B2_ENDPOINT
BASALT_UI_DRAW_B2_REGION=op://vps/basalt-ui-draw/B2_REGION
