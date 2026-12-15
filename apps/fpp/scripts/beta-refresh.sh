#!/usr/bin/env bash
# =============================================================================
# Beta refresh — a fresh production dump of v1 (MariaDB) → the beta host's Postgres schema.
# `make fpp-beta-refresh` (prod only). DELETES the beta's data: the importer's --replace empties
# fpp's tables and writes the dump in one transaction, and refuses unless the service has FPP_BETA=1.
#
# 1. mariadb-dump --single-transaction inside the mariadb container → gzip → a 0600 file in a 0700
#    temp dir on the host; refused without "-- Dump completed". The dump holds places and devices:
#    it never leaves the host and the trap removes it on every exit.
# 2. A one-off container of fpp-api's image and service environment (compose run: DATABASE_URL,
#    VISITOR_KEY, FPP_BETA) with the dump mounted read-only runs /app/import-v1.js: a dry run, then
#    --replace --apply with fpp-api stopped, so no live room writes during it. The trap starts it again,
#    except when the apply is refused because another fpp-api already runs (a rollout): that one serves.
# 3. Only the importer's report (counts, skipped ids and reasons, never names) reaches the output.
#
# Env (from the Makefile): IMAGE_TAG = the image the running fpp-api container uses (pin_all), plus
# the root .env.tpl values docker compose interpolates. The mariadb credentials are read inside the
# container, so no password reaches this shell.
# The cutover runs this once more, then removes FPP_BETA from apps/fpp/compose.yml.
# =============================================================================
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
COMPOSE=(docker compose -f apps/fpp/compose.yml)
: "${IMAGE_TAG:?IMAGE_TAG unset — run it through make fpp-beta-refresh (pins the running fpp-api image)}"

log() { echo "[$(date +%H:%M:%S)] $*"; }

WORK=$(mktemp -d /tmp/fpp-beta-refresh.XXXXXX)   # mktemp -d is mode 0700
DUMP="${WORK}/v1.sql.gz"
API=""
API_STOPPED=0

cleanup() {
  local rc=$?
  trap - EXIT
  rm -rf "${WORK}"
  if [[ ${API_STOPPED} -eq 1 ]]; then
    log "Starting fpp-api again"
    docker start "${API}" >/dev/null || { log "FAILED to start ${API} — start it by hand"; rc=1; }
  fi
  [[ ${rc} -eq 0 ]] || log "Beta refresh FAILED (exit ${rc})"
  exit "${rc}"
}
trap cleanup EXIT

# --- preflight ---------------------------------------------------------------------------------
[[ "$(docker inspect -f '{{.State.Running}}' mariadb 2>/dev/null)" == true ]] \
  || { echo "ERROR: mariadb container is not running."; exit 1; }
API=$(docker ps -a --filter "label=com.docker.compose.service=fpp-api" --format '{{.Names}}' | head -1)
[[ -n "${API}" ]] || { echo "ERROR: no fpp-api container (make fpp-api-up first)."; exit 1; }
docker run --rm --entrypoint test "${IMAGE_TAG}" -f /app/import-v1.js \
  || { echo "ERROR: ${IMAGE_TAG} has no /app/import-v1.js — the image predates the importer (free-planning-poker Dockerfile)."; exit 1; }

# One-off container: the service's environment and networks, no dependencies, no Traefik router
# (the labels would otherwise add it as a second backend of next.free-planning-poker.com), the dump
# read-only, run as this user so the 0600 file is readable. The report goes to the container's /tmp.
importer() {
  "${COMPOSE[@]}" run --rm --no-deps -T --label traefik.enable=false \
    --user "$(id -u):$(id -g)" -v "${DUMP}:/dump/v1.sql.gz:ro" \
    fpp-api bun /app/import-v1.js --dump /dump/v1.sql.gz --report /tmp/import-v1-report.json --replace "$@"
}

# --- 1. dump -----------------------------------------------------------------------------------
SECONDS=0
log "Dumping v1 (mariadb-dump --single-transaction)"
umask 077
# The container's own env holds the credentials and the database name; the single quotes keep this shell out of it.
docker exec mariadb sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" exec mariadb-dump --user=root \
    --ssl-verify-server-cert=0 --single-transaction --routines --triggers --events \
    --databases "$MARIADB_DATABASE"' | gzip -9 > "${DUMP}"
gzip -t "${DUMP}"
if ! grep -q '^-- Dump completed' <<<"$(gzip -dc "${DUMP}" | tail -n 5)"; then
  log "Dump incomplete: no '-- Dump completed' trailer"
  exit 1
fi
log "Dump verified: $(wc -c < "${DUMP}" | tr -d ' ') bytes, $(stat -c %a "${DUMP}") (${SECONDS}s)"

# --- 2. dry run --------------------------------------------------------------------------------
SECONDS=0
log "Dry run"
importer
log "Dry run done (${SECONDS}s)"

# --- 3. apply, fpp-api stopped -----------------------------------------------------------------
SECONDS=0
log "Stopping ${API} (drains for up to 30 s)"
docker stop "${API}" >/dev/null
API_STOPPED=1
log "Stopped (${SECONDS}s)"
# A RollHook rollout or a make fpp-api-up in the window would leave a live writer: refuse then.
RUNNING=$(docker ps --filter "label=com.docker.compose.service=fpp-api" --format '{{.Names}}')
# The old container stays down then: the running one replaced it.
[[ -z "${RUNNING}" ]] || { API_STOPPED=0; log "another fpp-api container is running (${RUNNING//$'\n'/ }) — not importing"; exit 1; }

SECONDS=0
log "Importing: --replace --apply"
importer --apply
log "Import done (${SECONDS}s)"

# --- 4. fpp-api back, then health --------------------------------------------------------------
SECONDS=0
docker start "${API}" >/dev/null
API_STOPPED=0
for _ in $(seq 1 24); do
  [[ "$(docker inspect -f '{{.State.Health.Status}}' "${API}")" == healthy ]] && break
  sleep 5
done
[[ "$(docker inspect -f '{{.State.Health.Status}}' "${API}")" == healthy ]] \
  || { log "fpp-api is not healthy 120 s after the start"; exit 1; }
log "fpp-api healthy (${SECONDS}s). Beta refresh complete."
