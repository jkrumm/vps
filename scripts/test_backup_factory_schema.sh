#!/usr/bin/env bash
# Test of backup-factory-schema.sh with stub ssh (runs the remote command locally) and
# stub Postgres binaries: rename only after a good sum, 12 kept, nothing else touched.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/factory-dump-test.XXXXXX")
trap 'rm -rf "${WORK}"' EXIT
BIN="${WORK}/bin"
mkdir -p "${BIN}"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "${BIN}/$1"; chmod +x "${BIN}/$1"; }
stub psql 'exit 0'
stub pg_isready 'exit 0'
stub pg_dump 'echo "${DUMP_BODY:-dump}"'
stub pg_restore 'exit "${RESTORE_RC:-0}"'
stub sleep 'exit 0'
# Options first, then the host, then the command. CORRUPT=1 damages the upload on its way.
stub ssh 'while [[ $1 == -o ]]; do shift 2; done; shift
if [[ -n ${CORRUPT:-} && $1 == *"cat > "* ]]; then { cat; echo damaged; } | bash -c "$1"; else bash -c "$1"; fi'

DEST="${WORK}/dest"
FOLDER="${DEST}/factory-4h"
run() { env PATH="${BIN}:${PATH}" PG_DEV_BIN="${BIN}" PG_DEV_BACKUP_DEST="stub:${DEST}" "$@" bash "${HERE}/backup-factory-schema.sh" > "${WORK}/log" 2>&1; }
fail() { echo "FAIL: $1"; cat "${WORK}/log"; exit 1; }
count() { find "${FOLDER}" -maxdepth 1 -name "$1" | wc -l | tr -d ' '; }

# Files the run must leave alone: a nightly folder, the factory's files, a stranger in factory-4h.
mkdir -p "${DEST}/20200101T031500Z" "${DEST}/factory-files" "${FOLDER}"
for f in 20200101T031500Z/shared.dump factory-files/blob 20200101T000000Z.dump factory-4h/notes.txt; do
  echo keep > "${DEST}/${f}"
done
untouched() {
  local f
  for f in 20200101T031500Z/shared.dump factory-files/blob 20200101T000000Z.dump factory-4h/notes.txt; do
    [[ "$(cat "${DEST}/${f}")" == keep ]] || fail "${f} touched"
  done
}
for i in $(seq -w 1 14); do echo old > "${FOLDER}/202001${i}T071500Z.dump"; done

run CORRUPT=1 && fail "a damaged upload passed"
[[ $(count '*Z.dump') == 14 ]] || fail "a damaged upload was renamed or pruned"
[[ $(count '*.partial') == 1 ]] || fail "no partial left of the damaged upload"
untouched

run RESTORE_RC=1 && fail "an unreadable dump passed"
[[ $(count '*Z.dump') == 14 ]] || fail "an unreadable dump was uploaded"
rm -f "${FOLDER}"/*.partial

run DUMP_BODY=fresh || fail "a good run failed"
[[ $(count '*Z.dump') == 12 ]] || fail "not 12 kept: $(count '*Z.dump')"
[[ $(count '*.partial') == 0 ]] || fail "a partial is left"
[[ "$(cat "${FOLDER}"/"$(date -u +%Y)"*.dump)" == fresh ]] || fail "the new dump is missing or wrong"
[[ ! -e "${FOLDER}/20200103T071500Z.dump" && -e "${FOLDER}/20200104T071500Z.dump" ]] || fail "not the newest were kept"
untouched
echo "ok: backup-factory-schema"
