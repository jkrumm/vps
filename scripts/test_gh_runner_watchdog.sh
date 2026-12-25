#!/usr/bin/env bash
# gh-runner-watchdog.sh against fake systemctl, journalctl and curl: a failed enabled unit is one push.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
mkdir -p "${tmp}/bin" "${tmp}/state"

cat >"${tmp}/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list-unit-files) printf 'actions.runner.dead.service enabled\nactions.runner.fine.service enabled\n' ;;
  list-units) echo 'actions.runner.fine.service loaded active running' ;;
  is-active)
    if [[ "$2" == actions.runner.dead.service ]]; then
      echo "${DEAD_STATE:-failed}"
      exit 3
    fi
    echo active
    ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "1.0 Listening for Jobs"\n' >"${tmp}/bin/journalctl"
cat >"${tmp}/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"${FAKE}/pushes"
cat >"${FAKE}/stdin"
exit "${CURL_EXIT:-0}"
EOF
chmod +x "${tmp}"/bin/*

run() {
  env PATH="${tmp}/bin:${PATH}" FAKE="${tmp}" STATE_DIRECTORY="${tmp}/state" \
    DOMAIN=example.com NTFY_TOKEN=secret-token "$@" bash "${here}/gh-runner-watchdog.sh" >"${tmp}/out" 2>&1
}
pushes() {
  if [[ -f "${tmp}/pushes" ]]; then grep -c 'ntfy' "${tmp}/pushes"; else echo 0; fi
}
fail() {
  echo "FAIL: $1" >&2
  cat "${tmp}/out" >&2
  exit 1
}

# a push that does not arrive fails the run, after the other units were still checked
if run CURL_EXIT=22; then fail "undelivered push exited 0"; fi
grep -q 'checked 1 runner' "${tmp}/out" || fail "active units not checked after a failed push"
rm -f "${tmp}/pushes"

run || fail "run with a delivered push exited non-zero"
[[ "$(pushes)" == 1 ]] || fail "expected one push, got $(pushes)"
grep -q 'actions.runner.dead.service' "${tmp}/pushes" || fail "push does not name the unit"
if grep -q 'secret-token' "${tmp}/pushes"; then fail "token on the command line"; fi
grep -q 'secret-token' "${tmp}/stdin" || fail "token not on stdin"

run || fail "second run exited non-zero"
[[ "$(pushes)" == 1 ]] || fail "pushed again within the repeat window"

# a due push without credentials fails the run
rm -rf "${tmp}/state" "${tmp}/pushes"
if run NTFY_TOKEN=; then fail "due push without a token exited 0"; fi
[[ "$(pushes)" == 0 ]] || fail "pushed without a token"

# one activating check is a restart in progress; twice in a row is a crash loop
reset() { rm -rf "${tmp}/state" "${tmp}/pushes"; }
check() { run DEAD_STATE="$1" || fail "run with a $1 unit exited non-zero"; }
expect() { [[ "$(pushes)" == "$1" ]] || fail "$2: expected $1 push(es), got $(pushes)"; }

reset
check activating
expect 0 "activating once"
check activating
expect 1 "activating twice in a row"
check activating
expect 1 "still activating within the repeat window"

reset
check activating
check active
check activating
expect 0 "activating, not twice in a row"

# a recovery forgets the last push: dying again is reported at once
reset
check failed
check active
check failed
expect 2 "failed, active, failed"

echo "gh-runner-watchdog: ok"
