#!/usr/bin/env bash
# Keeps an <app>-up off a RollHook rollout of the same service: two compose runs at once leave an
# extra replica, roll back the other's container or put the previous image back.
#   rollhook-guard.sh wait  <service>...          before the image pin: waits, then refuses
#   rollhook-guard.sh after <since> <service>...  after the up: fails when a job overlapped it
# RollHook has no lock a caller could hold, so a job that starts after `wait` is only reported.
# A RollHook that cannot be asked never blocks: the up goes on with a warning. Once `wait` has seen
# a job, a failed poll counts as still running, up to the limit.
set -u

mode=${1:-}
since=""
case "$mode" in
  wait) shift ;;
  after) since=${2:-}; shift 2 ;;
  *) echo "usage: rollhook-guard.sh wait <service>... | after <since> <service>..." >&2; exit 2 ;;
esac
[ "$#" -gt 0 ] || exit 2
services=" $* "

limit=${ROLLHOOK_WAIT_S:-300}
poll=${ROLLHOOK_POLL_S:-2}

warn() { echo "  ! RollHook jobs not checked for$services($1)" >&2; }

# Prints "<service> <job id> <status> <image>" for each job of these services that is in the way.
# The server container holds the secret, so it mints the short-lived read token itself.
blocking() {
  local token jobs
  # Its stderr is a sign-in link that carries the token: never let it reach a log.
  token=$(docker exec rollhook rollhook token create --scope read --ttl 10m --name make-deploy 2>/dev/null) || return 1
  jobs=$(ROLLHOOK_TOKEN="$token" docker exec -e ROLLHOOK_TOKEN -e ROLLHOOK_URL=http://127.0.0.1:7700 \
    rollhook rollhook jobs --limit 50 --format json) || return 1
  # A queued job may not name its Compose service yet: `app`, the image name, equals it here.
  jq -r --arg services "$services" --arg since "$since" '.[]
    | . as $job
    | select([.app, .service] | any(. as $name | $name != null and $name != "" and ($services | contains(" \($name) "))))
    | select(.status == "queued" or .status == "running" or ($since != "" and .updated_at > $since))
    | "\($job.app) \($job.id) \($job.status) \($job.image_tag)"' <<<"$jobs"
}

container=$(docker ps -q --filter name='^rollhook$') || { warn "docker ps failed"; exit 0; }
[ -n "$container" ] || { warn "no rollhook container"; exit 0; }

if [ "$mode" = after ]; then
  found=$(blocking) || { warn "query failed"; exit 0; }
  [ -z "$found" ] && exit 0
  echo "✗ a RollHook job overlapped this up:" >&2
  echo "$found" >&2
  echo "  check what runs (rollhook status <service>) and deploy the job's image again if it is not that one" >&2
  exit 1
fi

deadline=$((SECONDS + limit))
seen=""
while :; do
  if found=$(blocking); then
    [ -z "$found" ] && exit 0
    [ -n "$seen" ] || echo "  waiting for RollHook: $found" >&2
    seen=$found
  else
    # A job already seen is still running until a later poll says otherwise.
    [ -n "$seen" ] || { warn "query failed"; exit 0; }
    found=$seen
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "✗ refusing: RollHook is still deploying after ${limit} s, nothing was recreated:" >&2
    echo "$found" >&2
    exit 1
  fi
  sleep "$poll"
done
