#!/usr/bin/env bash
# =============================================================================
# The cutover's DNS step for free-planning-poker.com and www (free-planning-poker docs/v9/CUTOVER.md).
# `make fpp-apex-dns MODE=check|switch|back [EXPECT=vercel|tunnel] [CONFIRM=yes]` (prod only, through OP_RUN:
# CLOUDFLARE_MANAGE_TOKEN of the cloudflare skill).
#
# check   one line per name: apex or www, type, proxied or dns-only, and whether it points at Vercel or the tunnel.
#         EXPECT=vercel|tunnel exits 1 unless both lines are as before (vercel) or after (tunnel) the switch.
# switch  one batch, one transaction at Cloudflare: both records deleted, both created as proxied CNAMEs to the tunnel
#         (the target `next` already points at, so no tunnel id is read here). Traefik then answers the apex (fpp-api's
#         routers, the site's Worker routes once SITE_APEX_ROUTES is on) and redirects www (fpp-www).
# back    the reverse: the apex an A record to Vercel, www a CNAME to the apex, both DNS-only, as before the switch.
# Names are printed as apex and www only: op run masks the zone's name, which is also a 1Password value.
# =============================================================================
set -euo pipefail

MODE="${MODE:-check}"
EXPECT="${EXPECT:-}"
case "${MODE}" in
  check) ;;
  switch | back)
    [[ "${CONFIRM:-}" == yes ]] || { echo "refusing: MODE=${MODE} changes production DNS. Re-run with CONFIRM=yes"; exit 1; } ;;
  *) echo "usage: MODE=check|switch|back"; exit 2 ;;
esac
: "${CLOUDFLARE_MANAGE_TOKEN:?CLOUDFLARE_MANAGE_TOKEN unset — run it through make fpp-apex-dns}"

APEX=free-planning-poker.com
# Vercel's apex address: v1's record, which `back` writes again.
VERCEL=76.76.21.21
API=https://api.cloudflare.com/client/v4
# -H @<(auth_header): the token never reaches curl's command line, which every user of the host can list.
auth_header() { printf 'Authorization: Bearer %s\n' "${CLOUDFLARE_MANAGE_TOKEN}"; }

ZONE=$(curl -fsS "${API}/zones?name=${APEX}" -H @<(auth_header) | jq -r '.result[0].id // empty')
[[ -n "${ZONE}" ]] || { echo "ERROR: zone not found"; exit 1; }
ALL=$(curl -fsS "${API}/zones/${ZONE}/dns_records?per_page=100" -H @<(auth_header))
# The beta host is a proxied CNAME to the tunnel (docs/fpp-api.md): its target is the switch's target.
TUNNEL=$(jq -r --arg n "next.${APEX}" '.result[] | select(.name == $n and .type == "CNAME") | .content' <<<"${ALL}")
[[ "${TUNNEL}" == *.cfargotunnel.com ]] || { echo "ERROR: next is not a CNAME to the tunnel"; exit 1; }

records() {
  jq -c --arg apex "${APEX}" '[.result[] | select((.name == $apex or .name == "www." + $apex)
    and (.type == "A" or .type == "AAAA" or .type == "CNAME"))]' <<<"$1"
}

show() {
  records "$1" | jq -r --arg apex "${APEX}" --arg tunnel "${TUNNEL}" --arg vercel "${VERCEL}" '.[]
    | [(if .name == $apex then "apex" else "www" end), .type, (if .proxied then "proxied" else "dns-only" end),
       (if .content == $tunnel then "tunnel" elif .content == $vercel or .content == $apex then "vercel" else "other" end)]
    | @tsv' | sort
}

if [[ "${MODE}" == check ]]; then
  LINES=$(show "${ALL}")
  echo "${LINES}"
  [[ -n "${EXPECT}" ]] || exit 0
  case "${EXPECT}" in
    tunnel) WANT=$'apex\tCNAME\tproxied\ttunnel\nwww\tCNAME\tproxied\ttunnel' ;;
    vercel) WANT=$'apex\tA\tdns-only\tvercel\nwww\tCNAME\tdns-only\tvercel' ;;
    *) echo "EXPECT must be vercel or tunnel"; exit 2 ;;
  esac
  [[ "${LINES}" == "${WANT}" ]] || { echo "not as EXPECT=${EXPECT}"; exit 1; }
  echo "as expected: ${EXPECT}"
  exit 0
fi

DELETES=$(records "${ALL}" | jq -c '[.[] | {id}]')
if [[ "${MODE}" == switch ]]; then
  POSTS=$(jq -nc --arg apex "${APEX}" --arg t "${TUNNEL}" '[
    {type: "CNAME", name: $apex, content: $t, proxied: true, ttl: 1},
    {type: "CNAME", name: ("www." + $apex), content: $t, proxied: true, ttl: 1}]')
else
  POSTS=$(jq -nc --arg apex "${APEX}" --arg v "${VERCEL}" '[
    {type: "A", name: $apex, content: $v, proxied: false, ttl: 1},
    {type: "CNAME", name: ("www." + $apex), content: $apex, proxied: false, ttl: 1}]')
fi
RESULT=$(curl -sS -X POST "${API}/zones/${ZONE}/dns_records/batch" -H @<(auth_header) -H 'Content-Type: application/json' \
  --data "$(jq -nc --argjson d "${DELETES}" --argjson p "${POSTS}" '{deletes: $d, posts: $p}')")
[[ "$(jq -r .success <<<"${RESULT}")" == true ]] || { echo "ERROR: the batch failed, nothing changed:"; jq -c .errors <<<"${RESULT}"; exit 1; }
echo "[$(date +%H:%M:%S)] ${MODE} applied"
show "$(curl -fsS "${API}/zones/${ZONE}/dns_records?per_page=100" -H @<(auth_header))"
