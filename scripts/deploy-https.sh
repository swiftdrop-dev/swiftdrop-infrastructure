#!/usr/bin/env bash
# Installs or upgrades the HTTPS path's controllers (terraform var.public_https): cert-manager, then Traefik.
# Each: render the manifest (scratch file), helm upgrade --install --atomic, then confirm the AWS Load Balancer
# Controller's webhooks still admit a LoadBalancer Service and a pod (server-side dry runs, nothing created).
#
#   scripts/deploy-https.sh [cert-manager|traefik|all]   (default all; run scripts/render-values.sh first)
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require helm kubectl
CERT_MANAGER_VERSION=v1.21.3
TRAEFIK_VERSION=43.1.0
what="${1:-all}"
out="${TMPDIR:-/tmp}"

helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
helm repo add traefik https://traefik.github.io/charts --force-update >/dev/null
helm repo update jetstack traefik >/dev/null

webhooks_ok() {
  kubectl -n "$NAMESPACE" create service loadbalancer webhook-probe --tcp=80:80 --dry-run=server -o name >/dev/null \
    && kubectl -n "$NAMESPACE" run webhook-probe --image=public.ecr.aws/docker/library/alpine:3.22 --restart=Never \
         --dry-run=server -o name >/dev/null \
    && log "Load Balancer Controller webhooks admit a LoadBalancer Service and a pod"
}

if [[ "$what" == all || "$what" == cert-manager ]]; then
  log "cert-manager $CERT_MANAGER_VERSION"
  helm template cert-manager jetstack/cert-manager --version "$CERT_MANAGER_VERSION" -n cert-manager \
    -f "$ROOT/helm/cert-manager/values.yaml" > "$out/cert-manager.rendered.yaml"
  log "rendered: $(grep -c '^kind:' "$out/cert-manager.rendered.yaml") objects -> $out/cert-manager.rendered.yaml"
  helm upgrade --install cert-manager jetstack/cert-manager --version "$CERT_MANAGER_VERSION" \
    -n cert-manager --create-namespace -f "$ROOT/helm/cert-manager/values.yaml" --atomic --wait --timeout 10m
  webhooks_ok
fi

if [[ "$what" == all || "$what" == traefik ]]; then
  [[ -s "$ROOT/helm/traefik/values-generated.yaml" && "$(cat "$ROOT/helm/traefik/values-generated.yaml")" != "{}" ]] \
    || die "helm/traefik/values-generated.yaml is empty: enable public_https in Terraform and run scripts/render-values.sh"
  log "Traefik $TRAEFIK_VERSION"
  helm template traefik traefik/traefik --version "$TRAEFIK_VERSION" -n kube-system \
    -f "$ROOT/helm/traefik/values.yaml" -f "$ROOT/helm/traefik/values-generated.yaml" > "$out/traefik.rendered.yaml"
  log "rendered: $(grep -c '^kind:' "$out/traefik.rendered.yaml") objects -> $out/traefik.rendered.yaml"
  helm upgrade --install traefik traefik/traefik --version "$TRAEFIK_VERSION" -n kube-system \
    -f "$ROOT/helm/traefik/values.yaml" -f "$ROOT/helm/traefik/values-generated.yaml" --atomic --wait --timeout 15m
  webhooks_ok
  log "NLB: $(kubectl -n kube-system get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
fi
