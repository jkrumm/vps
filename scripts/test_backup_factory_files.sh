#!/usr/bin/env bash
# Proves scripts/backup-factory-files.sh with a stub psql and a stub ssh that runs
# the remote command here: the copy, the excludes, never deleting, and the count
# of names that are missing.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
command -v rsync >/dev/null 2>&1 || { echo "✗ test needs rsync" >&2; exit 1; }
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; src="$root/src"; dest="$root/dest"
mkdir -p "$bin" "$src/blobs/aa" "$src/marks/.work" "$dest"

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

fail=0
check() { "$@" || { echo "✗ $*" >&2; fail=1; }; }
run() { PATH="$bin:$PATH" PG_DEV_BIN="$bin" PG_DEV_BACKUP_DEST="host:$1" PG_DEV_BACKUP_FILES_SRC="$src" \
  bash "$here/backup-factory-files.sh" >"$root/out" 2>&1; }

copy="$dest/factory-files"
check run "$dest"
check test -f "$copy/blobs/aa/two"
check test -f "$copy/marks/shot.png"
check test ! -e "$copy/marks/.work"
check test ! -e "$copy/blobs/aa/x.partial"

rm "$src/blobs/aa/two"
check run "$dest"                      # gone at the source: the copy keeps it
check test -f "$copy/blobs/aa/two"

mkdir "$root/empty"
if run "$root/empty"; then echo "✗ a missing listed file passed" >&2; fail=1; fi
check grep -q '1 of 2 files' "$root/out"

[[ $fail -eq 0 ]] || { cat "$root/out" >&2; exit 1; }
echo "✓ backup-factory-files"
