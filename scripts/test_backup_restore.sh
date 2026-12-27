#!/usr/bin/env bash
# Proves the backup and restore scripts with stub aws, curl, docker, sqlite3 and sudo: the mail
# backup with and without each store, the Kuma push, and MariaDB and Postgres restores that drop
# nothing for a missing object or a cut dump.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; data="$root/data"; s3="$root/s3"
mkdir -p "$bin" "$data" "$s3"

# s3 cp to and from a folder; head-object reports the stored size.
cat > "$bin/aws" <<'STUB'
#!/usr/bin/env bash
obj() { echo "$S3/${1##*/}"; }
case "$1 $2" in
  "s3 ls") exit 0 ;;
  "s3 cp") if [[ $3 == s3://* ]]; then cp "$(obj "$3")" "$4"; else cp "$3" "$(obj "$4")"; fi ;;
  "s3api head-object") while [[ $1 != --key ]]; do shift; done; wc -c < "$(obj "$2")" | tr -d ' ' ;;
  *) exit 1 ;;
esac
STUB
cat > "$bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$ROOT/argv"
# The push URL arrives as a curl config (-K file): record the URL it names.
while [[ $# -gt 0 ]]; do
  [[ $1 != -K ]] || sed -n 's/^url = "\(.*\)"$/\1/p' "$2" >> "$ROOT/pushes"
  shift
done
[[ -z "${CURL_FAIL:-}" ]] || { echo "curl: (7) no route" >&2; exit 7; }
STUB
# "run": the container's script runs here, /data and /out being the mounted folders.
# The script is the last argument. A mounted /backup.dump is the host file. "exec": records the call and what was piped in.
cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == run ]]; then
  for a in "$@"; do
    case "$a" in
      *:/data) from=${a%:/data} ;;
      *:/out) to=${a%:/out} ;;
      *:/backup.dump:ro) dump=${a%:/backup.dump:ro} ;;
      HOST_UID=* | HOST_GID=*) export "${a?}" ;;
    esac
  done
  script=$a
  if [[ -n ${dump:-} ]]; then exec sh -c "${script//\/backup.dump/$dump}"; fi
  script=${script//\/data/$from}
  exec sh -euc "${script//\/out/$to}"
fi
echo "$*" >> "$ROOT/docker"
cat >> "$ROOT/docker"
STUB
cat > "$bin/sqlite3" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  ".backup "*) cp "$1" "${2#.backup }" ;;
  *) echo ok ;;
esac
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/apk"
# The container's chown runs here too; macOS has it in /usr/sbin, which the hygiene probe's PATH lacks.
cp "$bin/apk" "$bin/chown"
# A dump is whole when it ends in "end"; dropdb and createdb record that they ran.
cat > "$bin/pg_restore" <<'STUB'
#!/usr/bin/env bash
grep -qx end "${!#}"
STUB
printf '#!/usr/bin/env bash\necho dropdb >> "$ROOT/docker"\n' > "$bin/dropdb"
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/createdb"
# No passwordless sudo, and the password prompt succeeds.
printf '#!/usr/bin/env bash\n[[ $1 != -n ]]\n' > "$bin/sudo"
chmod +x "$bin"/*

export ROOT="$root" S3="$s3" PATH="$bin:$PATH" KUMA_RETRY_DELAY=0
export AWS_S3_BUCKET=bucket AWS_S3_ENDPOINT=http://s3.invalid MARIADB_DB=fpp MARIADB_ROOT_PASSWORD=s3cret
export UPTIME_KUMA_EMAIL_GATEWAY_BACKUP_PUSH_URL="http://kuma.invalid/push/x?status=up"

fail=0 failed=""
miss() { echo "✗ $*" >&2; fail=1; failed+="✗ $*"$'\n'; }
check() { "$@" || { miss "$*"; cat "$root/out" >&2; }; }
refuse() { if "$@"; then miss "passed: $*"; fi; }
backup() { rm -f "${s3:?}"/* "$root/pushes"; EMAIL_GATEWAY_DATA_DIR="$data" bash "$here/backup-email-gateway.sh" >"$root/out" 2>&1; }
pushed() { grep -q "$1" "$root/pushes"; }
archived() { tar -tzf "$s3"/email-gateway_*.tar.gz | sort | tr '\n' ' '; }

echo old > "$data/email-gateway.sqlite"; echo new > "$data/mail.sqlite"
check backup
check test "$(archived)" = "email-gateway.sqlite mail.sqlite "
check pushed 'push/x?status=up&msg=backup_ok'
refuse grep -q 'push/x' "$root/argv"              # the URL holds the monitor's token

rm "$data/email-gateway.sqlite"
check backup
check test "$(archived)" = "mail.sqlite "

# A push that fails is tried three times, logged, and does not fail the backup.
export CURL_FAIL=1
check backup
check test "$(grep -c . "$root/pushes")" = 3
check grep -q 'failed after 3 tries: curl: (7) no route' "$root/out"
refuse pushed status=down
unset CURL_FAIL

echo old > "$data/email-gateway.sqlite"; rm "$data/mail.sqlite"
refuse backup
check pushed status=down

restore() {
  rm -f "$root/docker"
  printf 'dump.sql.gz\n%s\n' "$MARIADB_DB" \
    | bash "$here/../apps/fpp/scripts/restore-mariadb.sh" >"$root/out" 2>&1
}
rm -f "${s3:?}"/*
refuse restore                                   # no such object
check test ! -e "$root/docker"

printf 'CREATE TABLE t (id int);\n' | gzip > "$s3/dump.sql.gz"
refuse restore                                   # whole stream, dump cut short
check grep -q 'nothing was changed' "$root/out"
check test ! -e "$root/docker"

printf 'CREATE TABLE t (id int);\n-- Dump completed on 2026-01-01\n' | gzip > "$root/good.gz"
head -c 30 "$root/good.gz" > "$s3/dump.sql.gz"
refuse restore                                   # stream cut short
check grep -q 'nothing was changed' "$root/out"
check test ! -e "$root/docker"

cp "$root/good.gz" "$s3/dump.sql.gz"
check restore
check grep -q 'DROP DATABASE' "$root/docker"
check grep -q 'CREATE TABLE t' "$root/docker"
refuse grep -q s3cret "$root/docker"

restore_pg() {
  rm -f "$root/docker"
  printf 'app\n' | POSTGRES_DB=app POSTGRES_USER=app POSTGRES_PASSWORD=s3cret BACKUP_FILE=pg.dump \
    bash "$here/restore-pg.sh" >"$root/out" 2>&1
}
printf 'cut\n' > "$s3/pg.dump"
refuse restore_pg                                # damaged dump
check grep -q 'nothing was changed' "$root/out"
check test ! -e "$root/docker"
printf 'end\n' > "$s3/pg.dump"
check restore_pg
check grep -qx dropdb "$root/docker"

# The failed checks print last: the hygiene probe keeps only the tail of a red run.
[[ $fail -eq 0 ]] || { cat "$root/out" >&2; printf '%s' "$failed" >&2; exit 1; }
echo "✓ backup-restore"
