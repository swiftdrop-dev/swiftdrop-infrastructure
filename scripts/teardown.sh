#!/usr/bin/env bash
# Removes the whole environment: the releases first (so the Load Balancer Controller deletes the ALB
# and ExternalDNS the api.<domain> record, which Terraform does not own), then `terraform destroy`.
# The bootstrap stack (state bucket, lock table, hosted zone) is kept.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform aws kubectl helm

cluster="$(tf_output cluster_name)"
region="$(tf_output region)"
alb="$(tf_output alb_name)"

echo "This destroys SwiftDrop in $region: cluster $cluster, Aurora (no final snapshot), Amazon MQ,"
echo "Valkey, every S3 bucket's contents, ECR images and secrets."
read -r -p "Type the cluster name to continue: " answer
[[ "$answer" == "$cluster" ]] || die "aborted"

use_cluster

if helm status swiftdrop -n "$NAMESPACE" >/dev/null 2>&1; then
  log "Uninstalling swiftdrop (deletes the ALB and api record)"
  helm uninstall swiftdrop -n "$NAMESPACE" --wait --timeout 10m
fi

log "Waiting for the Load Balancer Controller to delete the ALB"
for _ in $(seq 1 60); do
  if ! aws elbv2 describe-load-balancers --region "$region" --names "$alb" >/dev/null 2>&1; then
    break
  fi
  sleep 10
done

log "Deleting namespace $NAMESPACE (hook resources, PVCs of the optional in-cluster fallback)"
kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=true --timeout=5m

if helm status platform -n kube-system >/dev/null 2>&1; then
  log "Uninstalling the platform controllers"
  helm uninstall platform -n kube-system --wait --timeout 10m
fi

log "terraform destroy"
terraform -chdir="$TF_DIR" destroy

log "Done. Check the Billing console tomorrow for anything left behind."
