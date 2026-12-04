# GitHub Actions authenticates with OIDC: no AWS keys are stored in GitHub.
#
#   swiftdrop-ci-plan          swiftdrop-infrastructure, pull requests and main: read-only `terraform plan`.
#   swiftdrop-ci-deploy        swiftdrop-backend / swiftdrop-frontend on main (image push) and in their
#                              production environment (helm upgrade into the swiftdrop namespace,
#                              publish the frontend, invalidate CloudFront).
#   swiftdrop-ci-infra-apply   swiftdrop-infrastructure, production environment only (manual approval):
#                              `terraform apply`. Optional, see var.enable_ci_infra_apply.
#
# A job that declares `environment:` presents sub = repo:<org>/<repo>:environment:<name>, not the
# ref, so the deploy trust lists both forms. Pull requests from forks never receive an OIDC token.

locals {
  github_oidc_url = "token.actions.githubusercontent.com"
  github_oidc_provider_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : (
    "arn:${local.partition}:iam::${local.account_id}:oidc-provider/${local.github_oidc_url}"
  )
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 1 : 0

  url            = "https://${local.github_oidc_url}"
  client_id_list = ["sts.amazonaws.com"]
}

# ---------------------------------------------------------------------------------------------------
# Deploy role
# ---------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_deploy_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:sub"
      values = flatten([for repo in var.github_deploy_repos : [
        "repo:${var.github_org}/${repo}:ref:refs/heads/${var.github_deploy_branch}",
        "repo:${var.github_org}/${repo}:environment:production",
      ]])
    }
  }
}

resource "aws_iam_role" "ci_deploy" {
  name                 = "${var.project}-ci-deploy"
  description          = "GitHub Actions deploys from ${var.github_org} (${join(", ", var.github_deploy_repos)}): ${var.github_deploy_branch} and the production environment"
  assume_role_policy   = data.aws_iam_policy_document.ci_deploy_assume.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "ci_deploy" {
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "EcrPush"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [for repo in aws_ecr_repository.service : repo.arn]
  }

  statement {
    sid       = "EcrKms"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.main.arn]
  }

  statement {
    sid       = "Kubeconfig"
    actions   = ["eks:DescribeCluster"]
    resources = [module.eks.cluster_arn]
  }

  statement {
    sid       = "FrontendList"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.frontend.arn]
  }

  statement {
    sid       = "FrontendPublish"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.frontend.arn}/*"]
  }

  # Helm values rendered from Terraform outputs (hostnames and ARNs, no secrets): CI reads them
  # instead of Terraform state. The parameter is encrypted with the main key (EcrKms grants Decrypt).
  statement {
    sid       = "HelmValues"
    actions   = ["ssm:GetParameter"]
    resources = [aws_ssm_parameter.helm_swiftdrop_values.arn]
  }

  dynamic "statement" {
    for_each = var.enable_cloudfront ? [1] : []
    content {
      sid       = "InvalidateCdn"
      actions   = ["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation"]
      resources = aws_cloudfront_distribution.app[*].arn
    }
  }
}

resource "aws_iam_role_policy" "ci_deploy" {
  name   = "deploy"
  role   = aws_iam_role.ci_deploy.id
  policy = data.aws_iam_policy_document.ci_deploy.json
}

# ---------------------------------------------------------------------------------------------------
# Plan role (pull requests and main in the infrastructure repository)
# ---------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "infra_plan_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:sub"
      values = [
        "repo:${var.github_org}/${var.github_infra_repo}:pull_request",
        "repo:${var.github_org}/${var.github_infra_repo}:ref:refs/heads/main",
      ]
    }
  }
}

resource "aws_iam_role" "infra_plan" {
  name                 = "${var.project}-ci-plan"
  description          = "terraform plan from pull requests and main in ${var.github_org}/${var.github_infra_repo}"
  assume_role_policy   = data.aws_iam_policy_document.infra_plan_assume.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "infra_plan_read_only" {
  role       = aws_iam_role.infra_plan.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "infra_plan" {
  statement {
    sid       = "StateRead"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = ["arn:${local.partition}:s3:::${var.state_bucket}", "arn:${local.partition}:s3:::${var.state_bucket}/*"]
  }

  statement {
    sid       = "StateLock"
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem", "dynamodb:DescribeTable"]
    resources = ["arn:${local.partition}:dynamodb:${local.region}:${local.account_id}:table/${var.state_lock_table}"]
  }

  statement {
    sid       = "StateDecrypt"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [var.state_kms_key_arn]
  }

  # Refreshing secret versions during plan reads their values. Only collaborators with write access
  # can obtain this role (fork pull requests get no OIDC token); state holds the same values anyway.
  statement {
    sid       = "SecretsRefresh"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:${local.partition}:secretsmanager:${local.region}:${local.account_id}:secret:${var.project}/*"]
  }

  statement {
    sid       = "PlatformKeyDecrypt"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.main.arn]
  }
}

resource "aws_iam_role_policy" "infra_plan" {
  name   = "terraform-plan"
  role   = aws_iam_role.infra_plan.id
  policy = data.aws_iam_policy_document.infra_plan.json
}

# ---------------------------------------------------------------------------------------------------
# Apply role (infrastructure repository, production environment only)
# ---------------------------------------------------------------------------------------------------
# terraform apply manages IAM, KMS and the whole stack, so this role needs administrator rights.
# The only way to obtain it is a job in the production environment of the infrastructure repository,
# which requires a reviewer's approval. The workflow runs it only from workflow_dispatch on main.

data "aws_iam_policy_document" "infra_apply_assume" {
  count = var.enable_ci_infra_apply ? 1 : 0

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:sub"
      values   = ["repo:${var.github_org}/${var.github_infra_repo}:environment:production"]
    }
  }
}

resource "aws_iam_role" "infra_apply" {
  count = var.enable_ci_infra_apply ? 1 : 0

  name                 = "${var.project}-ci-infra-apply"
  description          = "terraform apply from the production environment of ${var.github_org}/${var.github_infra_repo}"
  assume_role_policy   = data.aws_iam_policy_document.infra_apply_assume[0].json
  max_session_duration = 7200
}

resource "aws_iam_role_policy_attachment" "infra_apply_admin" {
  count = var.enable_ci_infra_apply ? 1 : 0

  role       = aws_iam_role.infra_apply[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AdministratorAccess"
}

# ---------------------------------------------------------------------------------------------------
# Helm values for CI
# ---------------------------------------------------------------------------------------------------

resource "aws_ssm_parameter" "helm_swiftdrop_values" {
  name        = "/${var.project}/helm/swiftdrop-values"
  description = "Environment values for the swiftdrop Helm chart (same as scripts/render-values.sh writes)"
  type        = "SecureString"
  key_id      = aws_kms_key.main.arn
  tier        = "Standard"
  value       = local.helm_swiftdrop_values
}
