#!/usr/bin/env bash
# Configures the three GitHub repositories for the pipelines from Terraform outputs:
#   - a `production` environment in each repo, deployable from main only, with a required reviewer
#   - repository variables (role ARNs, cluster, bucket, distribution, URLs); none of them are secret
#   - the TF_VARS secret (terraform/terraform.tfvars) in the infrastructure repo, for CI plans
# Values are read from Terraform and passed to gh on stdin; nothing is echoed.
#
#   GITHUB_ORG=swiftdrop-dev REVIEWER=<github login> scripts/github-setup.sh
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform gh jq

org="${GITHUB_ORG:?set GITHUB_ORG}"
reviewer="${REVIEWER:?set REVIEWER (GitHub login of the required production reviewer)}"
infra="$org/swiftdrop-infrastructure"
backend="$org/swiftdrop-backend"
frontend="$org/swiftdrop-frontend"

reviewer_id="$(gh api "users/$reviewer" --jq .id)"

setvar() { # repo name value
  printf '%s' "$3" | gh variable set "$2" -R "$1" >/dev/null
  log "  $1: variable $2"
}

environment() { # repo
  gh api -X PUT "repos/$1/environments/production" --input - >/dev/null <<JSON
{
  "reviewers": [{ "type": "User", "id": $reviewer_id }],
  "prevent_self_review": false,
  "deployment_branch_policy": { "protected_branches": false, "custom_branch_policies": true }
}
JSON
  # Deployments only from main.
  if ! gh api "repos/$1/environments/production/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main; then
    gh api -X POST "repos/$1/environments/production/deployment-branch-policies" -f name=main -f type=branch >/dev/null
  fi
  log "  $1: environment production (reviewer $reviewer, main only)"
}

region="$(tf_output region)"
deploy_role="$(tf_output ci_deploy_role_arn)"
app_url="$(tf_output app_url)"

log "Infrastructure repo"
environment "$infra"
setvar "$infra" AWS_REGION "$region"
setvar "$infra" AWS_PLAN_ROLE_ARN "$(tf_output infra_plan_role_arn)"
apply_role="$(tf_output ci_infra_apply_role_arn)"
[[ -n "$apply_role" && "$apply_role" != null ]] && setvar "$infra" AWS_APPLY_ROLE_ARN "$apply_role"
setvar "$infra" TF_BACKEND_HCL "$(cat "$ROOT/terraform/backend.hcl")"
gh secret set TF_VARS -R "$infra" < "$ROOT/terraform/terraform.tfvars" >/dev/null
log "  $infra: secret TF_VARS"

log "Backend repo"
environment "$backend"
setvar "$backend" AWS_REGION "$region"
setvar "$backend" AWS_DEPLOY_ROLE_ARN "$deploy_role"
setvar "$backend" ECR_REGISTRY "$(tf_output ecr_registry)"
setvar "$backend" EKS_CLUSTER "$(tf_output cluster_name)"
setvar "$backend" HELM_VALUES_PARAMETER "$(tf_output helm_values_parameter)"
setvar "$backend" APP_URL "$app_url"
setvar "$backend" API_URL "$(tf_output api_url)"
setvar "$backend" INFRA_REPO "$infra"
setvar "$backend" CI_RUNNER_PROJECT "$(tf_output ci_runner_project)"

log "Frontend repo"
environment "$frontend"
setvar "$frontend" AWS_REGION "$region"
setvar "$frontend" AWS_DEPLOY_ROLE_ARN "$deploy_role"
setvar "$frontend" FRONTEND_BUCKET "$(tf_output frontend_bucket)"
setvar "$frontend" CLOUDFRONT_DISTRIBUTION_ID "$(tf_output cloudfront_distribution_id)"
setvar "$frontend" APP_URL "$app_url"
google_client_id="$(sed -nE 's/^google_client_id[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$ROOT/terraform/terraform.tfvars")"
[[ -n "$google_client_id" ]] && setvar "$frontend" GOOGLE_CLIENT_ID "$google_client_id"

log "Done."
