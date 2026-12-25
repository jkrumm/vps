#!/usr/bin/env bash
# Runs the real `make deploy` and `make verify` as on the VPS, in a scratch repo with stub
# docker, curl and traefik-sync.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; repo="$root/repo"
mkdir -p "$bin" "$repo/scripts"
cp "$here/../Makefile" "$repo/"
cp "$here/deploy-affected.awk" "$repo/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/scripts/traefik-sync.sh"

# ps -q: the service name is the container id, unless it is listed in $MISSING.
cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  ps) s=${!#}; s=${s##*=}; [[ " ${MISSING:-} " == *" $s "* ]] || echo "$s" ;;
  inspect) echo healthy ;;
  image) ;;
  *) exit 1 ;;
esac
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/curl"
chmod +x "$bin"/* "$repo/scripts/traefik-sync.sh"
export PATH="$bin:$PATH"
unset MAKEFLAGS MAKELEVEL MFLAGS APP

git -C "$repo" init -q
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base

fail=0
check() { "$@" || { echo "✗ $*" >&2; cat "$root/out" >&2; fail=1; }; }
refuse() { if "$@"; then echo "✗ passed: $*" >&2; cat "$root/out" >&2; fail=1; fi; }
run() { make -C "$repo" --no-print-directory ON_VPS=1 ENV=prod "$@" >"$root/out" 2>&1; }
said() { grep -q -- "$1" "$root/out"; }

# An infrastructure-only deploy still probes every known app.
echo "monitoring cron" > "$repo/.deploy-apps"
check run verify
check said 'verifying every known app: .*fpp.*weatherorb'
check said 'fpp-api: healthy'
check said 'weatherorb: healthy'

echo "fpp cron" > "$repo/.deploy-apps"
check run verify
check said 'verifying last deployed: fpp$'
refuse said 'weatherorb'

export MISSING=fpp-api
refuse run verify APP=fpp
check said 'no running container for service fpp-api'
unset MISSING

gone=0123456789012345678901234567890123456789
for baseline in "$gone" ""; do
  echo "$baseline" > "$repo/.deploy-sha"
  refuse run deploy
  check said 'baseline kept'
  check test "$(cat "$repo/.deploy-sha")" = "$baseline"
done

git -C "$repo" rev-parse HEAD > "$repo/.deploy-sha"
check run deploy
check said 'nothing to deploy'

[[ $fail -eq 0 ]] || exit 1
echo "✓ deploy-verify"
