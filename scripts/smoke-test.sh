#!/usr/bin/env bash
# Checks a deployment end to end: cluster health, DNS/TLS, the SPA through CloudFront, the API
# through CloudFront and directly, WAF, and (with credentials) a real sign-in.
#
#   scripts/smoke-test.sh
#   SMOKE_EMAIL=customer@demo.com SMOKE_PASSWORD=... scripts/smoke-test.sh
#
# Without Terraform state (CI), set APP_URL, API_URL, EKS_CLUSTER and AWS_REGION.
set -uo pipefail
source "$(dirname "$0")/lib.sh"
require aws kubectl curl

failures=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }

app="${APP_URL:-$(tf_output app_url)}"
api="${API_URL:-$(tf_output api_url)}"
use_cluster

log "Cluster"
check "all deployments available" bash -c \
  "kubectl -n $NAMESPACE get deploy -o jsonpath='{range .items[*]}{.status.availableReplicas}/{.spec.replicas}{\"\\n\"}{end}' | awk -F/ '\$1 < \$2 || \$1 == \"\" {bad=1} END {exit bad}'"
check "external secrets synced" bash -c \
  "! kubectl -n $NAMESPACE get externalsecrets -o jsonpath='{range .items[*]}{.status.conditions[0].status}{\"\\n\"}{end}' | grep -qv True"
check "ingress has an ALB" bash -c \
  "kubectl -n $NAMESPACE get ingress swiftdrop -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' | grep -q elb.amazonaws.com"

status() { curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$@"; }
ctype() { curl -sS -o /dev/null -w '%{content_type}' --max-time 15 "$@"; }

log "Frontend ($app)"
check "SPA index served" test "$(status "$app/")" = 200
check "client-side route served index.html" bash -c "[[ \"$(ctype "$app/parcels/does-not-exist")\" == text/html* ]]"
if [[ "$app" == https://* ]]; then
  check "HTTP redirects to HTTPS" test "$(status "${app/https:/http:}/")" = 301
else
  warn "app is served over plain HTTP (no CloudFront and no domain): TLS checks skipped"
fi

log "API through CloudFront and directly"
bases=("$app")
[[ "$api" != "$app" ]] && bases+=("$api") # without a custom domain the API is only behind CloudFront
for base in "${bases[@]}"; do
  code="$(status "$base/api/v1/tracking/public/SMOKE-TEST-0000")"
  check "$base public tracking answers from the API (got $code)" bash -c "[[ $code =~ ^(200|404)$ ]]"
  check "$base API errors are JSON, not the SPA" bash -c "[[ \"$(ctype "$base/api/v1/tracking/public/SMOKE-TEST-0000")\" == application/json* ]]"
  code="$(status "$base/api/v1/parcels")"
  check "$base protected endpoint needs a token (got $code)" bash -c "[[ $code =~ ^(401|403)$ ]]"
done

log "WAF"
code="$(status "$api/api/v1/tracking/public/x?id=1%27%20OR%20%271%27%3D%271")"
check "SQL injection probe blocked (got $code)" test "$code" = 403

if [[ -n "${SMOKE_EMAIL:-}" && -n "${SMOKE_PASSWORD:-}" ]]; then
  log "Sign-in"
  body="$(printf '{"email":"%s","password":"%s"}' "$SMOKE_EMAIL" "$SMOKE_PASSWORD")"
  response="$(curl -sS --max-time 15 -H 'content-type: application/json' -d "$body" "$app/api/v1/auth/login")"
  token="$(printf '%s' "$response" | sed -n 's/.*"\(accessToken\|token\)":"\([^"]*\)".*/\2/p')"
  check "login returns a token" test -n "$token"
  if [[ -n "$token" ]]; then
    check "token accepted by a protected endpoint" test "$(status -H "Authorization: Bearer $token" "$app/api/v1/notifications/unread-count")" = 200
  fi
else
  warn "SMOKE_EMAIL/SMOKE_PASSWORD not set: sign-in not tested"
fi

echo
if [[ $failures -eq 0 ]]; then log "All checks passed"; else die "$failures check(s) failed"; fi
