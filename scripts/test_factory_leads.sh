#!/usr/bin/env bash
# Proves scripts/factory-leads.sh with fake docker, iptables and systemctl: the walls, the slice, a
# second run that adds nothing, and what the trim keeps.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
fail=0
root=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$root"' EXIT
bin="$root/bin"; home="$root/home"; units="$root/units"; sbin="$root/sbin"
mkdir -p "$bin" "$home" "$units" "$sbin"
export STATE="$root/state"; mkdir -p "$STATE"; : >"$STATE/rules"; : >"$STATE/calls"
me="$(id -un)"

stub() { { echo '#!/usr/bin/env bash'; cat; } >"$bin/$1"; chmod +x "$bin/$1"; }
# A faked 12-core 24 GiB host: the caps are fixed and must be half of it.
stub nproc <<<'echo 12'
stub id <<STUB
case "\$1" in -u) echo 0 ;; -un) echo "$me" ;; esac
STUB
stub iptables <<'STUB'
shift; [ "$1" = -t ] || exit 9
table=$2; op=$3; chain=$4; shift 4
case "$op" in
  -C) grep -qxF -- "$table $chain $*" "$STATE/rules" ;;
  -I) echo "$table $chain $*" >>"$STATE/rules" ;;
  *) exit 9 ;;
esac
STUB
stub docker <<'STUB'
case "$1 $2" in
  "network create") echo "$*" >>"$STATE/calls"; : >"$STATE/network" ;;
  "network ls") [ ! -f "$STATE/network" ] || echo n1 ;;
  "network inspect") echo "br-leads false false" ;;
  "ps -aq") [ ! -f "$STATE/ps-fails" ] || exit 1; echo c1 ;;
  "inspect --format") cat "$STATE/mounts" ;;
  *) exit 9 ;;
esac
STUB
stub systemctl <<'STUB'
echo "systemctl $*" >>"$STATE/calls"
STUB
stub loginctl <<'STUB'
echo "loginctl $*" >>"$STATE/calls"
STUB
stub curl <<'STUB'
echo "curl $*" >>"$STATE/calls"
while [ "$1" != -o ]; do shift; done
printf 'mkdir -p "$HOME/.local/bin"; : >"$HOME/.local/bin/herdr-core"; chmod +x "$HOME/.local/bin/herdr-core"\n' >"$2"
STUB

run() {
  PATH="$bin:$PATH" FACTORY_LEADS_USER="$me" FACTORY_LEADS_HOME="$home" FACTORY_LEADS_DIR="$home/factory-leads" \
    FACTORY_LEADS_SYSTEMD_DIR="$units" FACTORY_LEADS_SBIN_DIR="$sbin" bash "$here/factory-leads.sh" "$@" >"$root/out" 2>&1
}
ok() { if ! "$@"; then echo "✗ $*" >&2; fail=1; fi; }
count() { grep -c -- "$1" "$2"; }

run setup || { cat "$root/out" >&2; fail=1; }
ok test "$(count '^filter DOCKER-USER -i br-leads -d .* -j DROP$' "$STATE/rules")" = 5
ok test "$(count '^filter INPUT -i br-leads -j DROP$' "$STATE/rules")" = 1
ok test "$(count '^mangle FORWARD -i br-leads -o tailscale0 -j DROP$' "$STATE/rules")" = 1
ok grep -qx 'CPUQuota=600%' "$units/factoryleads.slice"
ok grep -qx 'MemoryMax=12G' "$units/factoryleads.slice"
ok grep -qx 'CPUWeight=20' "$units/factoryleads.slice"
ok grep -qx "ExecStart=$sbin/factory-leads boot" "$units/factory-leads.service"
ok grep -qx 'After=docker.service' "$units/factory-leads.service"
ok grep -q 'enable_icc=false factory-leads' "$STATE/calls"
ok grep -q '^systemctl enable --quiet factory-leads.service' "$STATE/calls"
ok grep -q "^loginctl enable-linger $me" "$STATE/calls"
ok test -x "$home/.local/bin/herdr-core"
for f in hub out work ref accounts kit cache sock spool projects; do ok test -d "$home/factory-leads/$f"; done
ok test -n "$(find "$home/factory-leads/accounts" -maxdepth 0 -perm 700)"

rules=$(wc -l <"$STATE/rules")
run setup || { cat "$root/out" >&2; fail=1; }
# The boot unit runs the installed copy.
PATH="$bin:$PATH" FACTORY_LEADS_SYSTEMD_DIR="$units" bash "$sbin/factory-leads" boot >"$root/out" 2>&1 || { cat "$root/out" >&2; fail=1; }
ok test "$(wc -l <"$STATE/rules")" = "$rules"
ok test "$(count '^network create' "$STATE/calls")" = 1
ok test "$(count '^curl ' "$STATE/calls")" = 1

r="$home/factory-leads"
age() { python3 -c 'import os,sys,time
t=time.time()-int(sys.argv[2])*86400
for d,dirs,files in os.walk(sys.argv[1],topdown=False):
    for f in files+dirs: os.utime(os.path.join(d,f),(t,t),follow_symlinks=False)
    os.utime(d,(t,t))' "$1" "$2"; }
mk() { mkdir -p "$r/$1/sub"; echo x >"$r/$1/sub/file"; age "$r/$1" "$2"; }
mk work/1-1 30    # mounted -> kept
mk work/2-1 15    # idle -> removed
mk work/3-1 13    # recent -> kept
mk out/1-1.git 30 # mounted -> kept
mk out/2-1.git 15
mk projects/-factory-work-1-1 30 # its checkout stays -> kept
mk projects/-factory-work-2-1 15 # its checkout goes -> removed
mk projects/-factory-work-9-1 2  # recent -> kept
mk cache/bun/old@1.0.0@@@1 15
mk cache/bun/new@1.0.0@@@1 1
mk cache/bun/@scope/old@1.0.0@@@1 15
mk cache/bun/@scope/new@1.0.0@@@1 1
# A fresh unpack keeps the tarball's file dates.
mk cache/bun/unpacked@1.0.0@@@1 30; touch "$r/cache/bun/unpacked@1.0.0@@@1/sub"
# A link a lead planted must not lead the trim out of the cache.
mkdir -p "$root/outside/old"; age "$root/outside" 30
ln -s "$root/outside" "$r/cache/planted"
printf '%s\n' "$r/work/1-1" "$r/out/1-1.git" "$r/projects" / >"$STATE/mounts"

: >"$STATE/ps-fails"
ok test "$(run trim; echo $?)" = 1
ok test -d "$r/work/2-1"
rm "$STATE/ps-fails"

run trim || { cat "$root/out" >&2; fail=1; }
for kept in work/1-1 work/3-1 out/1-1.git projects/-factory-work-1-1 projects/-factory-work-9-1 \
  cache/bun/new@1.0.0@@@1 cache/bun/@scope/new@1.0.0@@@1 cache/bun/unpacked@1.0.0@@@1 cache/bun/@scope; do
  ok test -e "$r/$kept"
done
for gone in work/2-1 out/2-1.git projects/-factory-work-2-1 cache/bun/old@1.0.0@@@1 cache/bun/@scope/old@1.0.0@@@1; do
  ok test ! -e "$r/$gone"
done

ok test -d "$root/outside/old"

# A container that mounts a folder of the room holds everything in it.
mk work/4-1 30
echo "$r/work" >"$STATE/mounts"
run trim || { cat "$root/out" >&2; fail=1; }
ok test -e "$r/work/4-1"

[ "$fail" -eq 0 ] && echo "OK: factory-leads"
exit "$fail"
