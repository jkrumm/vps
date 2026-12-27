#!/usr/bin/env bash
# The RollHook stack lock through real <app>-up targets, with a fake docker: held around the up,
# waited for before the pin, refused at the limit.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; repo="$root/repo"
mkdir -p "$bin" "$repo/scripts"
cp "$here/../Makefile" "$repo/"
for app in basalt-ui-marketing basalt-ui-draw email-gateway fpp shutterflow; do
  mkdir -p "$repo/apps/$app"
  cp "$here/../apps/$app/.rollhook.lock" "$repo/apps/$app/" || exit 1
done
# shutterflow-up makes a directory under /home, which a test host may not have.
for tool in mkdir chmod; do
  printf '#!/bin/sh\ncase "$*" in */home/*) exit 0 ;; esac\nexec %s "$@"\n' "$(command -v $tool)" > "$bin/$tool"
done

# The fake compose records the image and whether the stack's lock was held (and fd 8 not passed on).
cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"up -d mariadb"*) ;;
  compose*)
    lock="$(dirname "$3")/.rollhook.lock"
    state=held; flock -n 7 7<"$lock" && state=free
    { true <&8; } 2>/dev/null && state=inherited
    echo "$IMAGE_TAG $state" >> "$FAKE/up.log" ;;
  ps*) echo app-1 ;;
  inspect*) cat "$FAKE/image" ;;
  image*) echo sha256:1 ;;
  *) exit 1 ;;
esac
STUB
# macOS ships no flock(1); Linux (CI, the VPS) runs the real one.
if ! command -v flock >/dev/null 2>&1; then
  cat > "$bin/flock" <<'STUB'
#!/usr/bin/env python3
import fcntl, sys, time
args = sys.argv[1:]
wait = None
if args[0] == "-n":
    wait, args = 0.0, args[1:]
elif args[0] == "-w":
    wait, args = float(args[1]), args[2:]
end = None if wait is None else time.monotonic() + wait
while True:
    try:
        fcntl.flock(int(args[0]), fcntl.LOCK_EX | fcntl.LOCK_NB)
        sys.exit(0)
    except BlockingIOError:
        if end is not None and time.monotonic() >= end:
            sys.exit(1)
        time.sleep(0.05)
STUB
fi
chmod +x "$bin"/*
export PATH="$bin:$PATH" FAKE="$root"
unset MAKEFLAGS MAKELEVEL MFLAGS APP ROLLHOOK_WAIT_S

reset() { rm -f "$root/up.log" "$root/held"; echo img:old > "$root/image"; }
up() { make -C "$repo" --no-print-directory ENV=prod OP_RUN= "$@" > "$root/out" 2>&1; }
fail() { echo "✗ $1" >&2; cat "$root/out" >&2; exit 1; }
# A rollout: takes the lock, runs for $2 seconds, leaves img:new behind.
rollout() {
  ( exec 8<"$repo/apps/$1/.rollhook.lock"; flock 8; : > "$root/held"; sleep "$2"; echo img:new > "$root/image" ) &
  until [ -e "$root/held" ]; do sleep 0.05; done
}

for app in basalt-ui-marketing basalt-ui-draw email-gateway fpp-api fpp shutterflow; do
  reset; up SHUTTERFLOW_LOCK="$root/shutterflow.lock" "$app-up" || fail "$app: idle up failed"
  [ -s "$root/up.log" ] || fail "$app: no up"
  grep -qv ' held$' "$root/up.log" && fail "$app: up outside the lock: $(cat "$root/up.log")"
done

reset; rollout basalt-ui-marketing 1
up basalt-ui-marketing-up || fail "rollout running: up failed"
grep -q 'waiting for the RollHook rollout' "$root/out" || fail "rollout running: did not wait"
[ "$(cat "$root/up.log")" = "img:new held" ] || fail "rollout running: pin read before the rollout ended"
wait

reset; rollout basalt-ui-marketing 3
up ROLLHOOK_WAIT_S=1 basalt-ui-marketing-up && fail "held past the limit: passed"
grep -q 'still held after 1 s' "$root/out" || fail "held past the limit: no refusal"
[ ! -e "$root/up.log" ] || fail "held past the limit: recreated"
wait

reset; rm "$repo/apps/basalt-ui-marketing/.rollhook.lock"
up basalt-ui-marketing-up && fail "no lock file: passed"
[ ! -e "$root/up.log" ] || fail "no lock file: recreated"

echo "✓ rollhook-lock"
