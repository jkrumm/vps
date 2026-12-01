#!/usr/bin/env bash
# Fresh-build proof of config/postgres/cluster.yaml (`make pg-fresh-build`): a scratch cluster on
# this machine is built from the declaration (`apply --no-schemas`), the newest nightly dump
# (scripts/backup-pg.sh; BACKUP_FILE=<name> for another) is restored into it, and `plan` against
# the scratch cluster must say in sync. The live server is not touched. The cluster and the dump,
# which holds production data, are removed on exit.
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PGC=(bun "${DOTFILES:-${HOME}/SourceRoot/dotfiles}/scripts/pg-cluster.ts")
CONFIG="${HERE}/../config/postgres/cluster.yaml"
PGBIN=/opt/homebrew/opt/postgresql@18/bin
PORT=5497
PREFIX="backups/vps/postgres"

log() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "FAIL: $*" >&2; exit 1; }
ref() { secrets-run read "op://$1" || die "cannot read op://$1"; }

SU=$(ref vps/config/POSTGRES_USER)
DB=$(ref vps/config/POSTGRES_DB)
AWS_ACCESS_KEY_ID=$(ref common/backblaze-s3/ACCESS_KEY_ID)
AWS_SECRET_ACCESS_KEY=$(ref common/backblaze-s3/SECRET_ACCESS_KEY)
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
BUCKET=$(ref common/backblaze-s3/BUCKET)
ENDPOINT=$(ref common/backblaze-s3/ENDPOINT)

FILE="${BACKUP_FILE:-}"
if [[ -z "${FILE}" ]]; then
  FILE=$(aws s3 ls "s3://${BUCKET}/${PREFIX}/" --endpoint-url "${ENDPOINT}" \
    | awk -v re="^postgres_${DB}_[0-9]+_[0-9]+[.]dump$" '$4 ~ re { print $4 }' | sort | tail -1)
fi
[[ -n "${FILE}" ]] || die "no dump found under ${PREFIX}/"

# /tmp, not TMPDIR: a unix socket path holds about 100 characters
WORK=$(mktemp -d /tmp/pg-vps-fresh.XXXXXX)
cleanup() {
  "${PGBIN}/pg_ctl" -D "${WORK}/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

log "download ${FILE}"
aws s3 cp "s3://${BUCKET}/${PREFIX}/${FILE}" "${WORK}/backup.dump" --endpoint-url "${ENDPOINT}" --only-show-errors

log "scratch cluster in ${WORK} (socket only)"
"${PGBIN}/initdb" -D "${WORK}/data" -U "${SU}" -E UTF8 --locale=en_US.UTF-8 -A trust >/dev/null
"${PGBIN}/pg_ctl" -D "${WORK}/data" -l "${WORK}/server.log" -w -o "-p ${PORT} -k ${WORK} -c listen_addresses=''" start >/dev/null
SCRATCH=(--config "${CONFIG}" --socket-dir "${WORK}" --port "${PORT}")

log "apply --no-schemas (roles, database privileges)"
"${PGC[@]}" apply "${SCRATCH[@]}" --no-schemas

log "restore ${FILE}"
"${PGBIN}/pg_restore" -h "${WORK}" -p "${PORT}" -U "${SU}" -d "${DB}" --exit-on-error "${WORK}/backup.dump"
TABLES=$("${PGBIN}/psql" -h "${WORK}" -p "${PORT}" -U "${SU}" -d "${DB}" -XAtc \
  "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema')")
[[ "${TABLES}" -gt 0 ]] || die "the restore left no tables"

log "plan against the restored cluster (${TABLES} tables)"
PLAN=$("${PGC[@]}" plan "${SCRATCH[@]}")
echo "${PLAN}"
grep -q '^plan: in sync' <<<"${PLAN}" || die "the restored cluster differs from the declaration (above)"
# The one drift a scratch cluster may carry: macOS spells the live server's libc locale
# en_US.UTF-8, and an existing database is never recreated.
OTHER=$(grep '^drift: ' <<<"${PLAN}" | grep -v "^drift: database ${DB}: locale is libc en_US.UTF-8, declared libc en_US.utf8 " || true)
[[ -z "${OTHER}" ]] || die "undeclared in the restored cluster (above)"

log "PASS: ${FILE} restored into a cluster built from the declaration, plan in sync"
