#!/usr/bin/env bash
# =============================================================================
# shutterflow-key-broker state backup — purge ledger volume → tar.gz → object storage (S3-compatible)
# Runs via cron (see cron/key-broker-state-backup). Manual: op run --env-file=.env.tpl -- ./scripts/backup-key-broker-state.sh
#
# The volume shutterflow-key-broker-state (compose project "shutterflow", apps/shutterflow/compose.yml)
# holds the broker's purge ledger: closed accounts and their grace periods. Nothing else keeps it; it
# cannot be rebuilt from git or 1Password (docs/object-storage.md). It is read through a one-shot alpine
# container, read-only, so the running broker is neither stopped nor touched. The run refuses a
# ledger that is missing or not JSON: an archive without it would pass every other check.
#
# Required env vars (from 1Password via .env.tpl):
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
#   AWS_S3_BUCKET, AWS_S3_ENDPOINT
# Optional:
#   UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL  (Uptime Kuma push monitor). Unset: the run is
#     logged as unmonitored and pushes nothing.
# =============================================================================
set -euo pipefail

# shellcheck source=scripts/lib-backup.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"

VOLUME="${KEY_BROKER_STATE_VOLUME:-shutterflow_shutterflow-key-broker-state}"
BACKUP_PREFIX="backups/vps/key-broker-state"
KUMA_URL="${UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL:-}"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_FILENAME="key-broker-state_${TIMESTAMP}.tar.gz"

# Dated: the audit reads the last line to see whether last night's run happened.
log() { echo "[$(date '+%F %T')] $*"; }

WORK=$(mktemp -d /tmp/key-broker-state-backup.XXXXXX)

cleanup() {
  local rc=$?
  rm -rf "${WORK}"
  if [[ ${rc} -ne 0 ]]; then
    log "Backup FAILED: ${BACKUP_FILENAME}"
    kuma_push "${KUMA_URL}" "down" "backup_failed"
  fi
}
trap cleanup EXIT

log "Starting backup: volume ${VOLUME} -> ${BACKUP_FILENAME}"
[[ -n "${KUMA_URL}" ]] || log "WARN: UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL is unset: this run is not monitored"

# docker run would create a missing volume empty and the backup would pass with no ledger in it.
docker volume inspect "${VOLUME}" > /dev/null

mkdir "${WORK}/out"
# Root in the container reads the volume's files; the archive is chowned back to the calling user.
docker run --rm \
  -v "${VOLUME}:/data:ro" \
  -v "${WORK}/out:/out" \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  alpine:3 sh -euc '
    apk add --no-cache -q jq >/dev/null
    jq -e . /data/purges.json > /dev/null || { echo "purges.json is missing or not JSON" >&2; exit 1; }
    tar -C /data -czf /out/state.tar.gz .
    chown "${HOST_UID}:${HOST_GID}" /out/state.tar.gz
  '

LOCAL_FILE="${WORK}/out/state.tar.gz"
tar -tzf "${LOCAL_FILE}" > "${WORK}/listing"
log "Archive entries: $(tr '\n' ' ' < "${WORK}/listing")"
LOCAL_SIZE=$(wc -c < "${LOCAL_FILE}" | tr -d ' ')

aws s3 cp "${LOCAL_FILE}" "s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}/${BACKUP_FILENAME}" \
  --endpoint-url "${AWS_S3_ENDPOINT}" \
  --storage-class STANDARD

REMOTE_SIZE=$(aws s3api head-object \
  --bucket "${AWS_S3_BUCKET}" --key "${BACKUP_PREFIX}/${BACKUP_FILENAME}" \
  --endpoint-url "${AWS_S3_ENDPOINT}" \
  --query ContentLength --output text)
if [[ "${REMOTE_SIZE}" != "${LOCAL_SIZE}" ]]; then
  log "Upload size mismatch: local ${LOCAL_SIZE}, remote ${REMOTE_SIZE}"
  exit 1
fi

log "Backup uploaded: s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}/${BACKUP_FILENAME} (${LOCAL_SIZE} bytes)"
log "Backup complete."
kuma_push "${KUMA_URL}" "up" "backup_ok"
