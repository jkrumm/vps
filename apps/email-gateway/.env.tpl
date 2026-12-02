# email-gateway scoped env template — materialized via `op inject` to
# apps/email-gateway/.env so RollHook's `docker compose up --scale` (which
# doesn't go through `op run`) can resolve ${VAR} interpolations in
# apps/email-gateway/compose.yml.
#
# Refresh after rotating any secret:
#   make email-gateway-env
#
# The resulting apps/email-gateway/.env is gitignored, chmod 644, and lives
# on VPS only. 644 (not 600) because the RollHook container runs as a
# non-root user whose uid doesn't match jkrumm's uid; VPS has no other
# shell users so the local-readability risk is bounded.

DOMAIN=op://vps/config/DOMAIN

EMAIL_GATEWAY_SECRET_KEY=op://vps/email-gateway/SECRET_KEY

# Amazon SES (eu-central-1), provisioned by email-gateway's scripts/ses-provision.ts.
# The IAM key is send-only, scoped to the identities + the email-gateway configuration
# set. SES is the only send provider;
# SES_SNS_TOPIC_ARN alone opens POST /webhooks/ses (SNS signature is its auth).
EMAIL_GATEWAY_SES_ACCESS_KEY_ID=op://vps/email-gateway/SES_ACCESS_KEY_ID
EMAIL_GATEWAY_SES_SECRET_ACCESS_KEY=op://vps/email-gateway/SES_SECRET_ACCESS_KEY
EMAIL_GATEWAY_SES_SNS_TOPIC_ARN=op://vps/email-gateway/SES_SNS_TOPIC_ARN
EMAIL_GATEWAY_RECEIVER_EMAIL=op://vps/email-gateway/RECEIVER_EMAIL
EMAIL_GATEWAY_SY_SERENDIPITY_RECEIVER_EMAIL=op://vps/email-gateway/SY_SERENDIPITY_RECEIVER_EMAIL

# Spam filter — shared IU endpoint creds (same item argo uses).
EMAIL_GATEWAY_LLM_BASE_URL=op://common/anthropic/OPENAI_BASE_URL
EMAIL_GATEWAY_LLM_API_KEY=op://common/anthropic/API_KEY

# Decision lane (Jev shadow verdicts). Default route is IU's unified endpoint
# (pplx-decider-v1-27b on the systemone API, reuses the LLM creds above, see DECISION_PROVIDER in compose.yml);
# this OpenRouter key is the alternative route (DECISION_PROVIDER=openrouter).
EMAIL_GATEWAY_OPENROUTER_API_KEY=op://common/openrouter/API_KEY

# /admin UI — basic auth password (user "admin"); /admin 404s when unset.
EMAIL_GATEWAY_ADMIN_PASSWORD=op://vps/email-gateway/ADMIN_PASSWORD

# /api/* bearer key (emails, stats, submissions); /api 404s when unset.
EMAIL_GATEWAY_API_KEY=op://vps/email-gateway/API_KEY

# Argo's bearer — read-only: GET /api/topics and /api/topics/:id on the mail host,
# nothing else. Min 32 chars.
EMAIL_GATEWAY_ARGO_READ_KEY=op://vps/email-gateway/ARGO_READ_KEY

# GET /sy-serendipity/requests bearer key — read-only feed for the SY Serendipity
# admin panel (Netlify). Opens nothing else; the route 404s when unset.
EMAIL_GATEWAY_SY_SERENDIPITY_READ_KEY=op://vps/email-gateway/SY_SERENDIPITY_READ_KEY

# POST /shutterflow bearer key — Shutterflow's auth-code mails. Opens nothing else;
# the route 404s when unset. The same field feeds apps/shutterflow/.env.tpl.
EMAIL_GATEWAY_SHUTTERFLOW_SECRET_KEY=op://vps/email-gateway/SHUTTERFLOW_SECRET_KEY

# The mini's tailnet name and IP: the mail core's door (https://<name>:8797) is reached by name,
# pinned to the IP through extra_hosts because the VPS has no MagicDNS. Not secrets; the same refs as apps/fpp.
MINI_TAILNET_NAME=op://vps/config/MINI_TAILNET_NAME
MINI_TAILSCALE_IP=op://vps/config/MINI_TAILSCALE_IP

# The owner-session bearer for the Cleanup page (48 chars): the same value as the mini's
# MAIL_CORE_TOKEN_SESSION. Copied from the mini's item with `secrets-run put`; rotate both together.
EMAIL_GATEWAY_MAIL_CORE_SESSION_TOKEN=op://vps/email-gateway/MAIL_CORE_SESSION_TOKEN

# IMAP ingest of hello@ from Proton Mail Bridge on the homelab (read-only),
# over the tailnet (ACL: tag:vps -> tag:homelab tcp:1143). Bridge's cert is
# self-signed for 127.0.0.1; the path is WireGuard-encrypted and ACL-scoped,
# so verification is skipped rather than pinned. Unset host -> ingest off.
EMAIL_GATEWAY_IMAP_HOST=op://common/config/HOMELAB_TAILSCALE_IP
EMAIL_GATEWAY_IMAP_USER=op://vps/email-gateway/IMAP_USER
EMAIL_GATEWAY_IMAP_PASSWORD=op://vps/email-gateway/IMAP_PASSWORD
# The other Bridge split-mode addresses (the same account's aliases), one user and
# password each; they sync as their own accounts. Mailboxes are discovered.
EMAIL_GATEWAY_IMAP_USER_2=op://vps/email-gateway/IMAP_USER_2
EMAIL_GATEWAY_IMAP_PASSWORD_2=op://vps/email-gateway/IMAP_PASSWORD_2
EMAIL_GATEWAY_IMAP_USER_3=op://vps/email-gateway/IMAP_USER_3
EMAIL_GATEWAY_IMAP_PASSWORD_3=op://vps/email-gateway/IMAP_PASSWORD_3
EMAIL_GATEWAY_IMAP_USER_4=op://vps/email-gateway/IMAP_USER_4
EMAIL_GATEWAY_IMAP_PASSWORD_4=op://vps/email-gateway/IMAP_PASSWORD_4

# Gmail IMAP ingest (imap.gmail.com, app password): its All Mail mailbox. A
# further account is GMAIL_IMAP_USER_2/GMAIL_IMAP_APP_PASSWORD_2 (up to _3): add
# the field to the item first: a reference to a missing field fails the inject.
EMAIL_GATEWAY_GMAIL_IMAP_USER=op://vps/email-gateway/GMAIL_IMAP_USER
EMAIL_GATEWAY_GMAIL_IMAP_APP_PASSWORD=op://vps/email-gateway/GMAIL_IMAP_APP_PASSWORD
