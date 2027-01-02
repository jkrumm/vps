#!/usr/bin/env bash
# Proves scripts/backup-factory-files.sh with a stub psql and a stub ssh that runs
# the remote command here: the copy, the excludes, never deleting, the count of
# names that are missing, and which pictures, thread files and agents' memory
# are copied (and which are left out).
set -u
here="$(cd "$(dirname "$0")" && pwd)"
command -v rsync >/dev/null 2>&1 || { echo "✗ test needs rsync" >&2; exit 1; }
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; src="$root/src"; dest="$root/dest"; mem="$root/memory"; memdir="$mem"
mkdir -p "$bin" "$src/blobs/aa" "$src/marks/.work" "$src/pictures" "$src/thread-files" "$src/plan-store/app.git" "$dest" \
  "$mem/-Users-x-SourceRoot-vps/memory" "$mem/-Users-x-software-factory-data-members-a/memory" \
  "$mem/-Users-x-other/memory" "$mem/-Users-x/memory"

printf '#!/usr/bin/env bash\nprintf "aa/one\\naa/two\\n"\n' > "$bin/psql"
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/pg_isready"
cat > "$bin/ssh" <<'STUB'
#!/usr/bin/env bash
while [[ "$1" == -o ]]; do shift 2; done
[[ "$1" == -l ]] && shift 2
shift
exec bash -c "$*"
STUB
chmod +x "$bin"/*

echo 1 > "$src/blobs/aa/one"; echo 2 > "$src/blobs/aa/two"
echo m > "$src/marks/shot.png"; echo w > "$src/marks/.work/tmp"; echo p > "$src/blobs/aa/x.partial"
echo p > "$src/pictures/photo.png"; echo c > "$src/thread-files/chat.json"
echo ref > "$src/plan-store/app.git/HEAD"
echo m > "$mem/-Users-x-SourceRoot-vps/memory/MEMORY.md"
echo n > "$mem/-Users-x-software-factory-data-members-a/memory/note.md"
echo o > "$mem/-Users-x-other/memory/other.md"
echo h > "$mem/-Users-x/memory/home.md"
echo s > "$mem/-Users-x-SourceRoot-vps/session.jsonl"

fail=0
check() { "$@" || { echo "✗ $*" >&2; fail=1; }; }
run() { PATH="$bin:$PATH" PG_DEV_BIN="$bin" PG_DEV_BACKUP_DEST="host:$1" PG_DEV_BACKUP_FILES_SRC="$src" \
  PG_DEV_BACKUP_MEMORY_SRC="$memdir" bash "$here/backup-factory-files.sh" >"$root/out" 2>&1; }

copy="$dest/factory-files"
check run "$dest"
check test -f "$copy/blobs/aa/two"
check test -f "$copy/marks/shot.png"
check test ! -e "$copy/marks/.work"
check test ! -e "$copy/blobs/aa/x.partial"
check test -f "$copy/pictures/photo.png"
check test -f "$copy/thread-files/chat.json"
check test -f "$copy/plan-store/app.git/HEAD"
check test -f "$copy/agent-memory/-Users-x-SourceRoot-vps/memory/MEMORY.md"
check test -f "$copy/agent-memory/-Users-x-software-factory-data-members-a/memory/note.md"
check test ! -e "$copy/agent-memory/-Users-x-other"
check test ! -e "$copy/agent-memory/-Users-x"
check test ! -e "$copy/agent-memory/-Users-x-SourceRoot-vps/session.jsonl"

memdir="$root/none"                    # no projects folder at all: an error, not a silent pass
if run "$dest"; then echo "✗ a missing projects folder passed" >&2; fail=1; fi
check grep -q 'no Claude Code projects folder' "$root/out"
memdir="$root/nomatch"                 # a folder with no allowed project: one log line, not a failure
mkdir -p "$memdir/-Users-x/memory"
check run "$dest"
check grep -q 'no matching folder' "$root/out"
memdir="$mem"

mkdir "$root/fresh"                  # no plan-store folder at the source: the copy still passes
mv "$src/plan-store" "$root/plan-store.away"
check run "$root/fresh"
check test ! -e "$root/fresh/factory-files/plan-store"
mv "$root/plan-store.away" "$src/plan-store"

rm "$src/blobs/aa/two"
check run "$dest"                      # gone at the source: the copy keeps it
check test -f "$copy/blobs/aa/two"

mkdir "$root/empty"
if run "$root/empty"; then echo "✗ a missing listed file passed" >&2; fail=1; fi
check grep -q '1 of 2 files' "$root/out"

[[ $fail -eq 0 ]] || { cat "$root/out" >&2; exit 1; }
echo "✓ backup-factory-files"
