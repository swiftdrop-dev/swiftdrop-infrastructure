# CodeBuild-hosted GitHub Actions runner for the backend deploy job.
#
# The EKS API endpoint is public only to var.admin_cidrs, so GitHub-hosted runners cannot reach it.
# The deploy job (`runs-on: codebuild-<project>-${{ github.run_id }}-${{ github.run_attempt }}`)
# runs in the private app subnets instead and reaches the private EKS endpoint.
#
# The repository is public, and anyone can put that label in a fork's workflow. So this runner is
# given no AWS permissions beyond its own logs and VPC networking: cluster access still comes only
# from the OIDC role swiftdrop-ci-deploy, which a fork can never assume (it needs main or the
# production environment). Its security group reaches nothing in the data tier, it runs one job at
# a time, and jobs time out after 30 minutes.
#
# The GitHub connection is created PENDING: complete it once in the console
# (Developer Tools > Settings > Connections) by installing the AWS Connector for GitHub app on the org.

resource "aws_codeconnections_connection" "github" {
  count = var.enable_ci_runner ? 1 : 0

  name          = "${var.project}-github"
  provider_type = "GitHub"
}

resource "aws_codebuild_source_credential" "github" {
  count = var.enable_ci_runner ? 1 : 0

  auth_type   = "CODECONNECTIONS"
  server_type = "GITHUB"
  token       = aws_codeconnections_connection.github[0].arn
}

resource "aws_cloudwatch_log_group" "ci_runner" {
  count = var.enable_ci_runner ? 1 : 0

  name              = "/aws/codebuild/${local.name}-ci-runner"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn
}

resource "aws_security_group" "ci_runner" {
  count = var.enable_ci_runner ? 1 : 0

  name        = "${local.name}-ci-runner"
  description = "CodeBuild GitHub Actions runner: HTTPS out only"
  vpc_id      = module.vpc.vpc_id
  tags        = { Name = "${local.name}-ci-runner" }
}

# HTTPS only: GitHub, ECR, S3, STS and the EKS API. No route to the data-tier ports is opened, and
# the data-tier security groups only admit the node security group.
resource "aws_vpc_security_group_egress_rule" "ci_runner_https" {
  count = var.enable_ci_runner ? 1 : 0

  security_group_id = aws_security_group.ci_runner[0].id
  description       = "HTTPS to GitHub, AWS APIs and the EKS endpoint"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "ci_runner_dns" {
  count = var.enable_ci_runner ? 1 : 0

  security_group_id = aws_security_group.ci_runner[0].id
  description       = "DNS to the VPC resolver"
  ip_protocol       = "udp"
  from_port         = 53
  to_port           = 53
  cidr_ipv4         = var.vpc_cidr
}

resource "aws_vpc_security_group_ingress_rule" "eks_api_from_ci_runner" {
  count = var.enable_ci_runner ? 1 : 0

  security_group_id            = module.eks.cluster_security_group_id
  description                  = "EKS private API endpoint from the CI runner"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.ci_runner[0].id
}

data "aws_iam_policy_document" "ci_runner_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "ci_runner" {
  count = var.enable_ci_runner ? 1 : 0

  name               = "${var.project}-ci-runner"
  description        = "CodeBuild GitHub Actions runner: logs and VPC networking only, no deploy rights"
  assume_role_policy = data.aws_iam_policy_document.ci_runner_assume.json
}

data "aws_iam_policy_document" "ci_runner" {
  count = var.enable_ci_runner ? 1 : 0

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.ci_runner[0].arn}:*"]
  }

  statement {
    sid       = "LogsKms"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.main.arn]
  }

  statement {
    sid       = "GitHubConnection"
    actions   = ["codeconnections:GetConnectionToken", "codeconnections:GetConnection", "codeconnections:UseConnection"]
    resources = [aws_codeconnections_connection.github[0].arn]
  }

  # CodeBuild creates the build ENI in the private subnets (documented VPC permissions). Describe
  # calls cannot be scoped; creating and deleting ENIs is limited to this account's private
  # subnets and the runner security group.
  statement {
    sid = "VpcDescribe"
    actions = [
      "ec2:DescribeDhcpOptions",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSubnets",
      "ec2:DescribeVpcs",
    ]
    resources = ["*"]
  }

  statement {
    sid     = "VpcEniManage"
    actions = ["ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface"]
    resources = concat(
      ["arn:${local.partition}:ec2:${local.region}:${local.account_id}:network-interface/*"],
      [for id in module.vpc.private_subnets : "arn:${local.partition}:ec2:${local.region}:${local.account_id}:subnet/${id}"],
      [aws_security_group.ci_runner[0].arn],
    )
  }

  statement {
    sid       = "VpcEni"
    actions   = ["ec2:CreateNetworkInterfacePermission"]
    resources = ["arn:${local.partition}:ec2:${local.region}:${local.account_id}:network-interface/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:AuthorizedService"
      values   = ["codebuild.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "ec2:Subnet"
      values   = [for id in module.vpc.private_subnets : "arn:${local.partition}:ec2:${local.region}:${local.account_id}:subnet/${id}"]
    }
  }
}

resource "aws_iam_role_policy" "ci_runner" {
  count = var.enable_ci_runner ? 1 : 0

  name   = "runner"
  role   = aws_iam_role.ci_runner[0].id
  policy = data.aws_iam_policy_document.ci_runner[0].json
}

resource "aws_codebuild_project" "ci_runner" {
  #checkov:skip=CKV_AWS_314:Logs go to CloudWatch Logs (logs_config below)
  count = var.enable_ci_runner ? 1 : 0

  name                   = "${local.name}-ci-runner"
  description            = "GitHub Actions runner in the VPC for ${var.github_org}/${var.github_runner_repo} deploys"
  service_role           = aws_iam_role.ci_runner[0].arn
  build_timeout          = 30
  concurrent_build_limit = 1
  encryption_key         = aws_kms_key.main.arn

  source {
    type     = "GITHUB"
    location = "https://github.com/${var.github_org}/${var.github_runner_repo}.git"
  }

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    type            = "LINUX_CONTAINER"
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
    privileged_mode = false
  }

  vpc_config {
    vpc_id             = module.vpc.vpc_id
    subnets            = module.vpc.private_subnets
    security_group_ids = [aws_security_group.ci_runner[0].id]
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.ci_runner[0].name
    }
  }

  depends_on = [aws_codebuild_source_credential.github, aws_iam_role_policy.ci_runner]
}

# Only queued GitHub Actions jobs of the deploy workflow start a build. The workflow name is chosen
# by whoever writes the workflow, so this filter prevents accidental use, not abuse (see above).
# Created once the GitHub connection is AVAILABLE (ci_runner_connection_ready): CodeBuild refuses a
# webhook on a PENDING connection.
resource "aws_codebuild_webhook" "ci_runner" {
  count = var.enable_ci_runner && var.ci_runner_connection_ready ? 1 : 0

  project_name = aws_codebuild_project.ci_runner[0].name
  build_type   = "BUILD"

  filter_group {
    filter {
      type    = "EVENT"
      pattern = "WORKFLOW_JOB_QUEUED"
    }
    filter {
      type    = "WORKFLOW_NAME"
      pattern = "^deploy$"
    }
  }
}
