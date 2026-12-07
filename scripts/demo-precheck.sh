#!/usr/bin/env bash
# Pre-demo check, run just before presenting, with scripts/demo-tunnel.sh running.
#
#   scripts/demo-precheck.sh                    # courier ready: qa2.courier on duty with a fresh Colombo location
#   scripts/demo-precheck.sh SWF-2026-XXXXXXXX  # also: the dispatcher's candidate list for that (unpinned) booking
#
# Reads the qa2 accounts from ~/.swiftdrop/qa2-accounts.env (QA2_ADMIN_PASSWORD for admin, QA2_PASSWORD otherwise).
# Prints statuses and counts only: no token, password or phone number.
set -euo pipefail
BASE="${DEMO_URL:-http://localhost:18000}"
case "$BASE" in http://localhost:*|http://127.0.0.1:*) ;; *) echo "refusing: credentials only through the local tunnel" >&2; exit 1;; esac
# shellcheck disable=SC1090
source ~/.swiftdrop/qa2-accounts.env
LAT="${DEMO_COURIER_LAT:-6.9271}" LNG="${DEMO_COURIER_LNG:-79.8612}"   # Colombo, inside ZONE_WP_COLOMBO
pass() { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; rc=1; }
rc=0

login() {   # login <email> <password> -> token (stdout only, never echoed by callers)
  curl -s -H 'content-type: application/json' -d "$(jq -nc --arg e "$1" --arg p "$2" '{email:$e,password:$p}')" \
    "$BASE/api/v1/auth/login" | jq -r '.token // empty'
}
api() { local t=$1; shift; curl -s -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }

echo "==> courier (qa2.courier)"
ct=$(login "$QA2_COURIER_EMAIL" "$QA2_PASSWORD"); [ -n "$ct" ] || { fail "courier sign-in"; exit 1; }
cid=$(api "$ct" "$BASE/api/v1/couriers/me" | jq -r '.userId // .data.userId // empty')
[ "$(api "$ct" -X PUT -d '{"isAvailable":true}' -o /dev/null -w '%{http_code}' "$BASE/api/v1/couriers/me/availability")" = 200 ] \
  && pass "on duty" || fail "set on duty"
code=$(api "$ct" -o /dev/null -w '%{http_code}' -d "$(jq -nc --argjson la "$LAT" --argjson lo "$LNG" \
  '{latitude:$la,longitude:$lo,accuracyMeters:10,recordedAt:(now|todate)}')" "$BASE/api/v1/tracking/couriers/me/location")
case "$code" in 2*) pass "location reported ($LAT, $LNG)";; 429) pass "location reported within the last few seconds (rate limit)";; *) fail "location report (HTTP $code)";; esac
unset ct

dt=$(login "$QA2_DISPATCHER_EMAIL" "$QA2_PASSWORD"); [ -n "$dt" ] || { fail "dispatcher sign-in"; exit 1; }
avail=$(api "$dt" "$BASE/api/v1/couriers" | jq --arg id "$cid" '[.[] | select(.userId == $id)][0].available')
[ "$avail" = true ] && pass "courier directory: qa2.courier available" || fail "courier directory: qa2.courier available=$avail"
held=$(api "$dt" "$BASE/api/v1/dispatch/jobs?status=ASSIGNED_PENDING_ACCEPTANCE&page=0&size=200" \
  | jq --arg id "$cid" '[(.data // .).content[] | select(.courierId == $id)] | length')
[ "$held" = 0 ] && pass "qa2.courier holds no pending offer" \
  || fail "qa2.courier holds $held pending offer(s): it is left out of candidate lists until the offer is accepted, declined or expires (60 s)"

if [ -n "${1:-}" ]; then
  echo "==> dispatcher candidates for $1"
  job=$(api "$dt" "$BASE/api/v1/dispatch/jobs/tracking/$1")
  jid=$(jq -r '(.data // .).id // empty' <<<"$job"); st=$(jq -r '(.data // .).status // empty' <<<"$job")
  pinned=$(jq -r '((.data // .).pickupLatitude != null)' <<<"$job")
  [ -n "$jid" ] || { fail "no dispatch job for $1 yet (wait a few seconds after booking)"; exit 1; }
  pass "job status $st, pickup pin: $pinned"
  cands=$(api "$dt" "$BASE/api/v1/dispatch/jobs/$jid/candidates")
  n=$(jq '(.data // .) | (if type == "array" then . else .candidates end) | length' <<<"$cands")
  mine=$(jq --arg id "$cid" '[(.data // .) | (if type == "array" then . else .candidates end)[] | select(.courierId == $id)] | length' <<<"$cands")
  [ "$n" -gt 0 ] && pass "$n candidate(s)" || fail "candidate list is empty"
  [ "$mine" -gt 0 ] && pass "qa2.courier is a candidate" || fail "qa2.courier is not a candidate"
fi
unset dt
[ $rc = 0 ] && echo "ready" || echo "NOT ready: see FAIL lines"
exit $rc
