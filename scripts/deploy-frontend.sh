#!/usr/bin/env bash
# Builds the React SPA and publishes it to the frontend bucket behind CloudFront.
#   scripts/deploy-frontend.sh /path/to/swiftdrop-frontend
#
# Hashed assets are cached for a year; index.html is never cached, so only it is invalidated.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform aws npm

frontend="${1:?usage: $0 <swiftdrop-frontend path>}"
[[ -f "$frontend/package.json" ]] || die "$frontend does not look like the swiftdrop-frontend repository"

bucket="$(tf_output frontend_bucket)"
distribution="$(tf_output cloudfront_distribution_id)"
google_client_id="${VITE_GOOGLE_CLIENT_ID:-}"
[[ -n "$google_client_id" ]] || warn "VITE_GOOGLE_CLIENT_ID is not set: Google sign-in will be hidden"

log "Building the SPA (API base /api/v1, same origin through CloudFront)"
(
  cd "$frontend"
  npm ci
  VITE_API_BASE_URL=/api/v1 VITE_GOOGLE_CLIENT_ID="$google_client_id" npm run build
)
dist="$frontend/dist"
[[ -f "$dist/index.html" ]] || die "build did not produce dist/index.html"

log "Uploading hashed assets"
aws s3 sync "$dist/assets" "s3://$bucket/assets" \
  --cache-control "public, max-age=31536000, immutable" --only-show-errors

log "Uploading other static files"
aws s3 sync "$dist" "s3://$bucket" --exclude "assets/*" --exclude "index.html" \
  --cache-control "public, max-age=3600" --only-show-errors

log "Uploading index.html (no-cache)"
aws s3 cp "$dist/index.html" "s3://$bucket/index.html" \
  --cache-control "no-cache, no-store, must-revalidate" --content-type "text/html; charset=utf-8" --only-show-errors

# Remove assets from older builds after the new index.html is live.
aws s3 sync "$dist" "s3://$bucket" --delete --exclude "index.html" --only-show-errors

log "Invalidating /index.html"
aws cloudfront create-invalidation --distribution-id "$distribution" --paths /index.html \
  --query 'Invalidation.Id' --output text

log "Published to $(tf_output app_url)"
