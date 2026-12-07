#!/usr/bin/env bash
# Checks a deployment end to end: cluster health, DNS/TLS, the SPA through CloudFront, the API
# through CloudFront and directly, WAF, and (with credentials) a real sign-in.
#
#   scripts/smoke-test.sh
#   SMOKE_EMAIL=customer@demo.com SMOKE_PASSWORD=... [SMOKE_API_URL=http://localhost:18000] scripts/smoke-test.sh
#
# Signed-in checks (with SMOKE_EMAIL/SMOKE_PASSWORD, a customer account): login, an authenticated GET and an
# authenticated POST (a booking). Any non-2xx fails, and an AUTH_CHECK_UNAVAILABLE answer fails explicitly. They run
# against SMOKE_API_URL (default: the app URL). Over plain HTTP, point it at a port-forward so the password never
# crosses the network unencrypted. SMOKE_RECIPIENT_EMAIL is the booking's recipient (SES sandbox: a verified inbox).
#
# Without Terraform state (CI), set APP_URL, API_URL, EKS_CLUSTER and AWS_REGION.
set -uo pipefail
source "$(dirname "$0")/lib.sh"
require aws kubectl curl jq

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
# The ALB Ingress (plain HTTP or CloudFront origin) and/or the HTTPS Ingress (Traefik behind an NLB).
has_alb=0; has_https=0
kubectl -n "$NAMESPACE" get ingress swiftdrop >/dev/null 2>&1 && has_alb=1
kubectl -n "$NAMESPACE" get ingress swiftdrop-https >/dev/null 2>&1 && has_https=1
if [[ $has_alb == 1 ]]; then
  check "ingress has an ALB" bash -c \
    "kubectl -n $NAMESPACE get ingress swiftdrop -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' | grep -q elb.amazonaws.com"
fi
if [[ $has_https == 1 ]]; then
  check "HTTPS ingress has the NLB" bash -c \
    "kubectl -n $NAMESPACE get ingress swiftdrop-https -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' | grep -q elb.amazonaws.com"
  check "TLS certificate issued (cert-manager Ready)" bash -c \
    "kubectl -n $NAMESPACE get certificate swiftdrop-https-tls -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -qx True"
fi

status() { curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$@"; }
ctype() { curl -sS -o /dev/null -w '%{content_type}' --max-time 15 "$@"; }

log "Frontend ($app)"
check "SPA index served" test "$(status "$app/")" = 200
check "client-side route served index.html" bash -c "[[ \"$(ctype "$app/parcels/does-not-exist")\" == text/html* ]]"
if [[ "$app" == https://* ]]; then
  # curl verifies the certificate: a 200 above already proves it is valid for this host.
  check "HTTP redirects to HTTPS" bash -c "[[ \"$(status "${app/https:/http:}/")\" =~ ^(301|308)$ ]]"
  days="$(echo | openssl s_client -connect "$(sed -E 's#https://([^/]+).*#\1#' <<<"$app"):443" -servername "$(sed -E 's#https://([^/:]+).*#\1#' <<<"$app")" 2>/dev/null \
    | openssl x509 -noout -enddate 2>/dev/null | sed 's/notAfter=//' | xargs -I{} date -d {} +%s 2>/dev/null)"
  check "certificate valid for 14+ more days" bash -c "[[ -n \"$days\" && $(( ${days:-0} - $(date +%s) )) -gt 1209600 ]]"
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

if [[ "$api" == *.sslip.io* ]]; then
  warn "HTTPS through the NLB (Traefik): no WAF on this path (WAF cannot attach to an NLB)"
else
  log "WAF"
  code="$(status "$api/api/v1/tracking/public/x?id=1%27%20OR%20%271%27%3D%271")"
  check "SQL injection probe blocked (got $code)" test "$code" = 403
fi

if [[ -n "${SMOKE_EMAIL:-}" && -n "${SMOKE_PASSWORD:-}" ]]; then
  signed="${SMOKE_API_URL:-$app}"
  if [[ "$signed" == http://* && "$signed" != http://localhost* && "$signed" != http://127.0.0.1* ]]; then
    die "refusing to send a password over plain HTTP to $signed: set SMOKE_API_URL to a port-forward"
  fi
  log "Signed in ($signed)"
  # signed_call <name> <expected 2xx regex> curl-args...: fails on any other status or on AUTH_CHECK_UNAVAILABLE.
  signed_call() {
    local name="$1" want="$2"; shift 2
    local out code body
    out="$(curl -sS --max-time 20 -w $'\n%{http_code}' "$@")"; code="${out##*$'\n'}"; body="${out%$'\n'*}"
    if [[ "$body" == *AUTH_CHECK_UNAVAILABLE* ]]; then fail "$name: AUTH_CHECK_UNAVAILABLE (gateway cannot check token state)"; return 1; fi
    if [[ "$code" =~ ^($want)$ ]]; then pass "$name (got $code)"; LAST_BODY="$body"; return 0; fi
    fail "$name (got $code)"; return 1
  }
  body="$(jq -nc --arg e "$SMOKE_EMAIL" --arg p "$SMOKE_PASSWORD" '{email:$e,password:$p}')"
  if signed_call "login" '2[0-9][0-9]' -H 'content-type: application/json' -d "$body" "$signed/api/v1/auth/login"; then
    token="$(jq -r '.token // .accessToken // empty' <<<"$LAST_BODY")"
    check "login returns a token" test -n "$token"
    auth=(-H "Authorization: Bearer $token")
    signed_call "authenticated GET /api/v1/parcels/customer/me" '2[0-9][0-9]' "${auth[@]}" "$signed/api/v1/parcels/customer/me"
    signed_call "authenticated GET /api/v1/notifications/unread-count" '2[0-9][0-9]' "${auth[@]}" "$signed/api/v1/notifications/unread-count"
    ref="smoke-$(date -u +%Y%m%d%H%M%S)"
    booking="$(jq -nc --arg r "$ref" --arg to "${SMOKE_RECIPIENT_EMAIL:-$SMOKE_EMAIL}" '{
      recipientName: ($r + "-recipient"), recipientPhone: "0771234567", recipientEmail: $to,
      recipientAddress: "12 Temple Rd, Kandy", pickupAddress: "45 Galle Rd, Colombo 03", description: ($r + "-parcel"),
      weightKg: 2.5, parcelSize: "M", fragile: false, paymentMethod: "CASH", fromZoneCode: "ZONE_WP_COLOMBO",
      toZoneCode: "ZONE_CP_KANDY", deliveryType: "STANDARD", senderName: ($r + "-sender"), senderPhone: "0711234567"}')"
    if signed_call "authenticated POST /api/v1/parcels (booking $ref)" '2[0-9][0-9]' "${auth[@]}" -H 'content-type: application/json' -d "$booking" "$signed/api/v1/parcels"; then
      log "booked $(jq -r '(.data // .).trackingNumber' <<<"$LAST_BODY")"
    fi
  fi
else
  warn "SMOKE_EMAIL/SMOKE_PASSWORD not set: sign-in not tested"
fi

echo
if [[ $failures -eq 0 ]]; then log "All checks passed"; else die "$failures check(s) failed"; fi
