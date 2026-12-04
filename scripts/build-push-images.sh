#!/usr/bin/env bash
# Builds every backend image (and the frontend nginx image) for linux/amd64 and pushes it to ECR,
# tagged with the backend repository's git SHA. CI does this on every push to main
# (swiftdrop-backend .github/workflows/deploy.yml); use this as the fallback from a laptop.
#
#   scripts/build-push-images.sh /path/to/swiftdrop-backend [/path/to/swiftdrop-frontend]
#
# Prints the tag to pass to scripts/deploy.sh.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform aws docker git

backend="${1:?usage: $0 <swiftdrop-backend path> [swiftdrop-frontend path]}"
frontend="${2:-}"
[[ -d "$backend/services" ]] || die "$backend does not look like the swiftdrop-backend repository"

git -C "$backend" diff --quiet HEAD -- || die "$backend has uncommitted changes: images must match a commit"
tag="$(git -C "$backend" rev-parse --short=12 HEAD)"
registry="$(tf_output ecr_registry)"
region="$(tf_output region)"

log "Logging in to $registry"
aws ecr get-login-password --region "$region" | docker login --username AWS --password-stdin "$registry" >/dev/null

push() {
  local name="$1" context="$2" image="$registry/swiftdrop/$1:$tag"
  if aws ecr describe-images --region "$region" --repository-name "swiftdrop/$name" --image-ids "imageTag=$tag" >/dev/null 2>&1; then
    log "$name:$tag already in ECR"
    return
  fi
  log "Building $name"
  docker build --platform linux/amd64 -t "$image" "$context"
  docker push "$image"
}

push api-gateway "$backend/api-gateway"
for dir in "$backend"/services/*/; do
  name="$(basename "$dir")"
  [[ -f "$dir/Dockerfile" ]] && push "$name" "$dir"
done

if [[ -n "$frontend" ]]; then
  # In-cluster nginx variant only; the production SPA goes to S3 (scripts/deploy-frontend.sh).
  push frontend "$frontend"
fi

log "Images pushed with tag $tag"
echo "$tag"
