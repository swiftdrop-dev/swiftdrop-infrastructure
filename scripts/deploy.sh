#!/usr/bin/env bash
# Installs or upgrades the cluster platform and the SwiftDrop release.
#
#   scripts/deploy.sh <image-tag>          platform + swiftdrop
#   SKIP_PLATFORM=1 scripts/deploy.sh <tag> swiftdrop only
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform aws kubectl helm

tag="${1:?usage: $0 <image-tag (git SHA pushed to ECR)>}"

"$ROOT/scripts/render-values.sh"
use_cluster

# The namespace comes first: the platform chart binds the CI deploy group inside it.
log "Ensuring namespace $NAMESPACE"
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace "$NAMESPACE" app.kubernetes.io/part-of=swiftdrop --overwrite >/dev/null

if [[ -z "${SKIP_PLATFORM:-}" ]]; then
  log "Installing the platform chart into kube-system"
  "$ROOT/scripts/helm-repos.sh"
  helm dependency build "$ROOT/helm/platform" >/dev/null
  helm upgrade --install platform "$ROOT/helm/platform" \
    --namespace kube-system \
    -f "$ROOT/helm/platform/values-generated.yaml" \
    --wait --timeout 10m
fi

log "Installing swiftdrop ($tag)"
helm upgrade --install swiftdrop "$ROOT/helm/swiftdrop" \
  --namespace "$NAMESPACE" \
  -f "$ROOT/helm/swiftdrop/values-generated.yaml" \
  --set-string global.imageTag="$tag" \
  --wait --timeout 15m

kubectl -n "$NAMESPACE" get deployments
log "Deployed. Next: scripts/deploy-frontend.sh, then scripts/smoke-test.sh"
