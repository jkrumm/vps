#!/usr/bin/env bash
# Proves backup-key-broker-state.sh with stub aws, curl and docker: the archive holds the ledger and
# restores from the object, a missing volume is refused before anything is uploaded, and an unset
# Kuma URL is logged and pushes nothing.
set -u
shopt -s nullglob
command -v jq >/dev/null || { echo "✗ the test needs jq on the host" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; vols="$root/vols"; s3="$root/s3"
mkdir -p "$bin" "$vols" "$s3"

# s3 cp to and from a folder; head-object reports the stored size.
cat > "$bin/aws" <<'STUB'
#!/usr/bin/env bash
obj() { echo "$S3/${1##*/}"; }
case "$1 $2" in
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
STUB
# docker volume inspect: the volume must exist. docker run: a named volume is mounted from $VOLS
# (created empty when missing, as the real daemon does), a host path as is; the script runs here.
cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == volume ]]; then
  [[ -d "$VOLS/$3" ]] || { echo "Error: No such volume: $3" >&2; exit 1; }
  exit 0
fi
[[ $1 == run ]] || exit 1
shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    -v) shift
        src=${1%%:*}; dst=${1#*:}; dst=${dst%%:*}
        case "$dst" in
          /data) from="$VOLS/$src"; mkdir -p "$from" ;;
          /out) to="$src" ;;
        esac ;;
    -e) shift; export "$1" ;;
    alpine:3) break ;;
  esac
  shift
done
script="${@: -1}"
script=${script//\/data/$from}
script=${script//\/out/$to}
exec sh -euc "$script"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/apk"
# The container's chown runs here too; macOS has it in /usr/sbin, which the hygiene probe's PATH lacks.
cp "$bin/apk" "$bin/chown"
chmod +x "$bin"/*

export ROOT="$root" S3="$s3" VOLS="$vols" PATH="$bin:$PATH"
export AWS_S3_BUCKET=bucket AWS_S3_ENDPOINT=http://s3.invalid KUMA_RETRY_DELAY=0
export UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL="http://kuma.invalid/push/x?status=up"
ledger="$vols/shutterflow_shutterflow-key-broker-state"

fail=0
check() { "$@" || { echo "✗ $*" >&2; cat "$root/out" >&2; fail=1; }; }
refuse() { if "$@"; then echo "✗ passed: $*" >&2; fail=1; fi; }
backup() { rm -f "${s3:?}"/* "$root/pushes"; bash "$here/backup-key-broker-state.sh" > "$root/out" 2>&1; }
pushed() { grep -q "$1" "$root/pushes"; }

# The ledger, as the broker keeps it.
mkdir -p "$ledger" && printf '{"purges":[{"account":"a1","until":"2027-01-01"}]}\n' > "$ledger/purges.json"

check backup
objects=("$s3"/key-broker-state_*.tar.gz)
check test "${#objects[@]}" = 1
check pushed 'push/x?status=up&msg=backup_ok'

# The object restores into a scratch directory to the same ledger bytes.
scratch="$root/restore"; mkdir "$scratch"
check tar -xzf "${objects[0]}" -C "$scratch"
check cmp "$scratch/purges.json" "$ledger/purges.json"

# A ledger that is missing or not JSON is refused: nothing is uploaded and the run is pushed down.
rm "$ledger/purges.json"
refuse backup
leftover=("$s3"/*)
check test "${#leftover[@]}" = 0
check pushed 'status=down&msg=backup_failed'
printf 'not json' > "$ledger/purges.json"
refuse backup
leftover=("$s3"/*)
check test "${#leftover[@]}" = 0
printf '{"purges":[{"account":"a1","until":"2027-01-01"}]}\n' > "$ledger/purges.json"

# A missing volume (a mistyped name) is refused before docker run creates an empty one.
export KEY_BROKER_STATE_VOLUME=shutterflow_typo
refuse backup
check test ! -e "$vols/shutterflow_typo"
leftover=("$s3"/*)
check test "${#leftover[@]}" = 0
check pushed 'status=down&msg=backup_failed'
unset KEY_BROKER_STATE_VOLUME

# Without a Kuma URL the run still backs up, says it is unmonitored and pushes nothing.
unset UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL
check backup
objects=("$s3"/key-broker-state_*.tar.gz)
check test "${#objects[@]}" = 1
check grep -q 'WARN: UPTIME_KUMA_KEY_BROKER_STATE_BACKUP_PUSH_URL is unset' "$root/out"
check test ! -e "$root/pushes"

[[ $fail -eq 0 ]] || { cat "$root/out" >&2; exit 1; }
echo "✓ backup-key-broker-state"
