#!/usr/bin/env bash
# =============================================================================
# basalt-ui-draw object backup — server-side copy of draw/prod/ into backups/vps/draw-objects/
# Runs via cron (see cron/draw-objects-backup). Manual: op run --env-file=.env.tpl -- ./scripts/backup-draw-objects.sh
#
# The nightly Postgres dump holds the drawings' rows but not their objects: a restore without them
# would leave drawings that point at nothing. Objects are immutable, so a sync only adds. The copy
# lives in the SAME bucket as its source: it protects against an application bug or a delete by the
# app's key, not against the loss of the bucket.
#
# Retention: B2 lifecycle rule on prefix `backups/vps/` (see backup-pg.sh) expires the copies, and
# the next run copies them again. The backup key cannot delete.
#
# Required env vars (from 1Password via .env.tpl):
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
#   AWS_S3_BUCKET, AWS_S3_ENDPOINT
#   UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL  (Uptime Kuma push monitor)
# =============================================================================
set -euo pipefail

# shellcheck source=scripts/lib-backup.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"

SOURCE_PREFIX="draw/prod/"
BACKUP_PREFIX="backups/vps/draw-objects/"

# Dated: the audit reads the last line to see whether last night's run happened.
log() { echo "[$(date '+%F %T')] $*"; }

# Number of objects under a prefix (`aws s3 ls` exits 1 on an empty prefix, list-objects-v2 does not).
count_keys() {
  local keys
  keys=$(aws s3api list-objects-v2 --bucket "${AWS_S3_BUCKET}" --prefix "$1" \
    --endpoint-url "${AWS_S3_ENDPOINT}" --query 'Contents[].[Key]' --output text) || return 1
  grep -cv -e '^None$' -e '^$' <<<"${keys}" || true
}

on_exit() {
  local rc=$?
  if [[ ${rc} -ne 0 ]]; then
    log "Backup FAILED: draw objects"
    kuma_push "${UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL:-}" "down" "backup_failed"
  fi
}
trap on_exit EXIT

log "Starting backup: ${SOURCE_PREFIX} -> ${BACKUP_PREFIX}"

# Counted before the sync: an object written while it runs must not fail the check.
SOURCE_COUNT=$(count_keys "${SOURCE_PREFIX}")

# metadata-directive: a multipart copy would otherwise ask for object tags, which B2 does not serve.
aws s3 sync "s3://${AWS_S3_BUCKET}/${SOURCE_PREFIX}" "s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}" \
  --endpoint-url "${AWS_S3_ENDPOINT}" \
  --copy-props metadata-directive \
  --only-show-errors

COPY_COUNT=$(count_keys "${BACKUP_PREFIX}")

if (( COPY_COUNT < SOURCE_COUNT )); then
  log "Copy is short: source ${SOURCE_COUNT} objects, copy ${COPY_COUNT}"
  exit 1
fi

log "Backup complete: source ${SOURCE_COUNT} objects, copy ${COPY_COUNT}"
kuma_push "${UPTIME_KUMA_DRAW_OBJECTS_BACKUP_PUSH_URL:-}" "up" "backup_ok"
