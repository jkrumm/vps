#!/usr/bin/env bash
# =============================================================================
# The software factory's files → the HomeLab, beside the mini's Postgres dumps.
# Dev-host only. The texts and pictures of Specs, Reports, Concepts and Decisions
# are files under the factory's data directory (blobs/, marks/); the database
# holds only their names, so a dump alone restores rows that open empty.
#
# The last step of backup-pg-dev.sh, after the database backup is uploaded,
# drilled and pruned: a failure here costs none of those, it only fails the run
# (no heartbeat). Alone: ./scripts/backup-factory-files.sh.
#
# 1. Reads every name from factory.artifact_revisions (database shared). Names
#    BEFORE the copy: the factory writes rows all night.
# 2. Copies blobs/ and marks/ (not marks/.work, not *.partial), pictures/,
#    thread-files/ and plan-store/ (the plan stores: bare git repos, the only copy
#    of work repos' plans) where they exist, into <dest>/factory-files (mode 700).
#    One growing folder, not one per night: new and changed files only, nothing
#    is ever deleted there.
# 3. Copies the agents' memory: <memory>/<project>/memory/ of each Claude Code
#    project folder whose name ends in -SourceRoot, or contains -SourceRoot- or
#    -software-factory-data-members-, into factory-files/agent-memory/. Nothing
#    else of a project folder is copied.
# 4. Fails, naming the count, unless every name is a file in the copy.
#
# Env (all optional):
#   PG_DEV_BACKUP_DEST        as in backup-pg-dev.sh
#   PG_DEV_BACKUP_FILES_SRC   the factory's data directory
#                             (default $FACTORY_DATA_DIR, else ~/.software-factory/data)
#   PG_DEV_BACKUP_MEMORY_SRC  the Claude Code projects folder
#                             (default ~/.claude/projects)
# =============================================================================
set -euo pipefail
umask 077

DEST="${PG_DEV_BACKUP_DEST:-homelab:/mnt/hdd/backups/vps-mini-postgres}"
DEST_HOST="${DEST%%:*}"
DEST_PATH="${DEST#*:}"
FILES_DEST="${DEST_PATH}/factory-files"
SRC="${PG_DEV_BACKUP_FILES_SRC:-${FACTORY_DATA_DIR:-${HOME}/.software-factory/data}}"
MEMORY_SRC="${PG_DEV_BACKUP_MEMORY_SRC:-${HOME}/.claude/projects}"
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-pg-dev.sh
source "${HERE}/lib-pg-dev.sh"

log() { echo "[$(date +%H:%M:%S)] $*"; }
# shellcheck disable=SC2086
remote() { ssh ${SSH_OPTS} "${DEST_HOST}" "$@"; }

[[ "${DEST_PATH}" == /* && "${DEST_PATH}" != "/" ]] || { echo "ERROR: PG_DEV_BACKUP_DEST needs an absolute path, got '${DEST}'"; exit 1; }
pg_select_target || exit 1

NAMES=$(pg_exec psql -d shared -At -v ON_ERROR_STOP=1 -c "SELECT DISTINCT blob FROM factory.artifact_revisions ORDER BY 1")
[[ -n "${NAMES}" ]] || { echo "ERROR: factory.artifact_revisions names no file, nothing to check the copy against"; exit 1; }
TOTAL=$(printf '%s\n' "${NAMES}" | wc -l | tr -d ' ')

[[ -d "${SRC}/blobs" ]] || { echo "ERROR: no blobs folder in ${SRC} (PG_DEV_BACKUP_FILES_SRC)"; exit 1; }
FOLDERS=("${SRC}/blobs")
for folder in marks pictures thread-files plan-store; do
  [[ ! -d "${SRC}/${folder}" ]] || FOLDERS+=("${SRC}/${folder}")
done

# Only the factory's own projects: the home folder's and temporary folders' memory stay on the mini.
MEMORY_PROJECTS=()
for project in "${MEMORY_SRC}"/*/; do
  name="${project%/}"
  name="${name##*/}"
  case "${name}" in
    *-SourceRoot | *-SourceRoot-* | *-software-factory-data-members-*) ;;
    *) continue ;;
  esac
  [[ -d "${project}memory" ]] || continue
  MEMORY_PROJECTS+=("${name}")
done

copy_files() {
  remote "umask 077 && mkdir -p '${FILES_DEST}' && chmod 700 '${FILES_DEST}'" || return 1
  rsync -rt --exclude='/marks/.work' --exclude='*.partial' -e "ssh ${SSH_OPTS}" \
    "${FOLDERS[@]}" "${DEST_HOST}:${FILES_DEST}/" || return 1
}
copy_memory() {
  local name
  for name in "${MEMORY_PROJECTS[@]}"; do
    remote "umask 077 && mkdir -p '${FILES_DEST}/agent-memory/${name}/memory'" || return 1
    rsync -rt -e "ssh ${SSH_OPTS}" "${MEMORY_SRC}/${name}/memory/" \
      "${DEST_HOST}:${FILES_DEST}/agent-memory/${name}/memory/" || return 1
  done
}
# Three attempts, 120 s apart: a HomeLab that drops off the tailnet costs a wait, not the copy.
retry_copy() {
  local what="$1" attempt
  shift
  for attempt in 1 2 3; do
    "$@" && return 0
    if [[ ${attempt} -lt 3 ]]; then
      log "${what} attempt ${attempt} failed; retrying in 120s"
      sleep 120
    fi
  done
  echo "ERROR: ${what} to ${DEST_HOST} failed after 3 attempts"
  exit 1
}

log "factory files: ${SRC} → ${DEST_HOST}:${FILES_DEST}/"
retry_copy "copy of the factory's files" copy_files
[[ -d "${MEMORY_SRC}" ]] || { echo "ERROR: no Claude Code projects folder at ${MEMORY_SRC} (PG_DEV_BACKUP_MEMORY_SRC)"; exit 1; }
if [[ ${#MEMORY_PROJECTS[@]} -eq 0 ]]; then
  log "agent memory: no matching folder in ${MEMORY_SRC}"
else
  log "agent memory: ${#MEMORY_PROJECTS[@]} folder(s) from ${MEMORY_SRC} → ${DEST_HOST}:${FILES_DEST}/agent-memory/"
  retry_copy "copy of the agents' memory" copy_memory
fi

MISSING=$(printf '%s\n' "${NAMES}" | remote "cd '${FILES_DEST}/blobs' && n=0 && while IFS= read -r f; do [ -f \"\$f\" ] || n=\$((n + 1)); done && echo \$n")
[[ "${MISSING}" == "0" ]] || { echo "ERROR: ${MISSING} of ${TOTAL} files named in factory.artifact_revisions are missing from the copy"; exit 1; }
log "factory files: all ${TOTAL} names of factory.artifact_revisions are in the copy"
