#!/usr/bin/env bash
# Adds this machine's current public IP to the EKS API allowlist (admin_cidrs) when it has changed, e.g. on demo day:
#
#   scripts/allow-my-ip.sh          # shows the plan, asks before applying
#
# Only the cluster's endpoint allowlist changes (targeted plan: 0 add, 1 change, 0 destroy). Existing addresses stay.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform aws curl
ip="$(curl -s --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')"
[[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not read the public IP (got '$ip')"
tfvars="$ROOT/terraform/terraform.tfvars"
if grep -qF "\"$ip/32\"" "$tfvars"; then log "$ip/32 is already in admin_cidrs"; exit 0; fi
log "Adding $ip/32 to admin_cidrs"
sed -i -E "s|^(admin_cidrs *= *\[)|\1\"$ip/32\", |" "$tfvars"
grep -E '^admin_cidrs' "$tfvars"
eval "$(aws configure export-credentials --format env)"
cd "$ROOT/terraform"
terraform plan -input=false -target='module.eks.aws_eks_cluster.this[0]' -out=allow-my-ip.tfplan
read -r -p "Apply this plan? [y/N] " answer
[[ "$answer" == y ]] || { rm -f allow-my-ip.tfplan; die "not applied (terraform.tfvars already lists $ip/32; remove it by hand if unwanted)"; }
terraform apply -input=false allow-my-ip.tfplan; rm -f allow-my-ip.tfplan
until kubectl version --request-timeout=8s >/dev/null 2>&1; do sleep 10; done
log "kubectl works from $ip"
