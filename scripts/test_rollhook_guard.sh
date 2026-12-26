#!/usr/bin/env bash
# scripts/rollhook-guard.sh through a real <app>-up, with a fake docker: wait, refusal, overlap.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; repo="$root/repo"
mkdir -p "$bin" "$repo/scripts"
cp "$here/../Makefile" "$repo/"
cp "$here/rollhook-guard.sh" "$repo/scripts/"

# `rollhook jobs` prints $FAKE/jobs.<n> on its n-th call, else $FAKE/jobs.
cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"token create"*) echo "https://x/#token=rha_test" >&2; echo rha_test ;;
  *" jobs "*)
    n=$(($(cat "$FAKE/n" 2>/dev/null || echo 0) + 1)); echo "$n" > "$FAKE/n"
    f="$FAKE/jobs.$n"; [ -e "$f" ] || f="$FAKE/jobs"
    cat "$f" ;;
  *"name=^rollhook$"*) echo rh1 ;;
  compose*) echo "$IMAGE_TAG" >> "$FAKE/up.log" ;;
  ps*) echo app-1 ;;
  inspect*) cat "$FAKE/image" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$bin/docker" "$repo/scripts/rollhook-guard.sh"
export PATH="$bin:$PATH" FAKE="$root" ROLLHOOK_POLL_S=0
unset MAKEFLAGS MAKELEVEL MFLAGS APP

job() { printf '[{"id":"j1","app":"%s","service":"%s","status":"%s","image_tag":"img:new","updated_at":"%s"}]' "$1" "$1" "$2" "$3"; }
past=2000-01-01T00:00:00Z future=2999-01-01T00:00:00Z
reset() { rm -f "$root"/jobs* "$root/n" "$root/up.log"; echo img:old > "$root/image"; job basalt-ui-marketing success "$past" > "$root/jobs"; }
up() { make -C "$repo" --no-print-directory ENV=prod OP_RUN= basalt-ui-marketing-up > "$root/out" 2>&1; }
fail() { echo "✗ $1" >&2; cat "$root/out" >&2; exit 1; }

reset; up || fail "idle: refused"
grep -q rha_test "$root/out" && fail "idle: token printed"
[ "$(cat "$root/up.log")" = img:old ] || fail "idle: did not up the pinned image"

# A running job: waited for, and the pin is read only after it.
reset; job basalt-ui-marketing running "$past" > "$root/jobs.1"
up || fail "running then done: refused"
grep -q 'waiting for RollHook' "$root/out" || fail "running then done: did not wait"
[ -e "$root/up.log" ] || fail "running then done: no up"

for status in running queued; do
  reset; job basalt-ui-marketing "$status" "$past" > "$root/jobs"
  ROLLHOOK_WAIT_S=0 up && fail "$status job: passed"
  grep -q 'refusing: RollHook is still deploying' "$root/out" || fail "$status job: no refusal"
  [ ! -e "$root/up.log" ] || fail "$status job: recreated"
done

# A failed poll after a job was seen must not let the up through.
reset; job basalt-ui-marketing running "$past" > "$root/jobs.1"; echo 'not json' > "$root/jobs.2"
up || fail "failed poll: refused"
[ "$(cat "$root/n")" -ge 3 ] || fail "failed poll: stopped waiting"

reset; job email-gateway running "$past" > "$root/jobs"
ROLLHOOK_WAIT_S=0 up || fail "other app's job: refused"

reset; job basalt-ui-marketing success "$future" > "$root/jobs.2"
up && fail "overlapping job: passed"
grep -q 'overlapped this up' "$root/out" || fail "overlapping job: not reported"

reset; echo 'not json' > "$root/jobs"
up || fail "unreadable jobs: blocked"
grep -q 'RollHook jobs not checked' "$root/out" || fail "unreadable jobs: silent"

echo "✓ rollhook-guard"
