#!/usr/bin/env bash
# Shared helpers for the operator scripts. Source it; do not run it.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$ROOT/terraform"
NAMESPACE="${NAMESPACE:-swiftdrop}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

require() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required but not installed"
  done
}

# tf_output NAME -> raw value of a Terraform output of the main stack
tf_output() {
  terraform -chdir="$TF_DIR" output -raw "$1"
}

# CI has no Terraform state: it sets EKS_CLUSTER and AWS_REGION instead.
use_cluster() {
  local region cluster
  region="${AWS_REGION:-$(tf_output region)}"
  cluster="${EKS_CLUSTER:-$(tf_output cluster_name)}"
  aws eks update-kubeconfig --region "$region" --name "$cluster" --alias "$cluster" >/dev/null
  log "kubectl context: $cluster ($region)"
}
