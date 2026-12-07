# EKS Pod Identity: every workload that calls AWS gets its own role, bound to one service account.
# No AWS credentials are stored in the cluster, and node roles are unreachable from pods (IMDS hop limit 1).

# ---------------------------------------------------------------------------------------------------
# Platform controllers (installed by helm/platform into kube-system)
# ---------------------------------------------------------------------------------------------------

module "aws_lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name                            = "${local.name}-aws-lb-controller"
  attach_aws_lb_controller_policy = true

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

module "external_dns_pod_identity" {
  count   = var.use_custom_domain ? 1 : 0
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name                          = "${local.name}-external-dns"
  attach_external_dns_policy    = true
  external_dns_hosted_zone_arns = [data.aws_route53_zone.public[0].arn]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "external-dns"
    }
  }
}

module "cluster_autoscaler_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name                             = "${local.name}-cluster-autoscaler"
  attach_cluster_autoscaler_policy = true
  cluster_autoscaler_cluster_names = [module.eks.cluster_name]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "cluster-autoscaler"
    }
  }
}

# External Secrets Operator reads only the swiftdrop/* secrets and the RDS-managed master secret.
module "external_secrets_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name                                  = "${local.name}-external-secrets"
  attach_external_secrets_policy        = true
  external_secrets_create_permission    = false
  external_secrets_kms_key_arns         = [aws_kms_key.main.arn]
  external_secrets_secrets_manager_arns = ["arn:${local.partition}:secretsmanager:${local.region}:${local.account_id}:secret:${var.project}/*"]
  external_secrets_ssm_parameter_arns   = []

  additional_policy_arns = {
    aurora_master = aws_iam_policy.read_aurora_master_secret.arn
  }

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "external-secrets"
    }
  }
}

data "aws_iam_policy_document" "read_aurora_master_secret" {
  statement {
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [local.db_master_secret_arn]
  }
  statement {
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.main.arn]
  }
}

resource "aws_iam_policy" "read_aurora_master_secret" {
  name        = "${local.name}-read-aurora-master-secret"
  description = "Lets External Secrets read the RDS-managed Aurora master secret for the database bootstrap job"
  policy      = data.aws_iam_policy_document.read_aurora_master_secret.json
}

# ---------------------------------------------------------------------------------------------------
# Managed add-ons (associated through the add-on, see eks.tf)
# ---------------------------------------------------------------------------------------------------

module "ebs_csi_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name                      = "${local.name}-ebs-csi"
  attach_aws_ebs_csi_policy = true
  aws_ebs_csi_kms_arns      = [aws_kms_key.main.arn]
}

module "cloudwatch_observability_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  # IAM name_prefix is limited to 38 characters ("swiftdrop-prod-cloudwatch-observability-" is 40).
  name = "${local.name}-cw-observability"
  additional_policy_arns = {
    agent = "arn:${local.partition}:iam::aws:policy/CloudWatchAgentServerPolicy"
    xray  = "arn:${local.partition}:iam::aws:policy/AWSXrayWriteOnlyAccess"
  }
}

# ---------------------------------------------------------------------------------------------------
# Application services that call AWS directly
# ---------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

locals {
  # Least-privilege statements per service. Services not listed need no AWS access.
  service_policies = {
    # Proof-of-delivery photos and receipts, through presigned URLs; the delivery code (OTP) by email.
    "parcel-service" = [
      {
        actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        resources = ["${aws_s3_bucket.pod.arn}/pod/*", "${aws_s3_bucket.pod.arn}/receipts/*"]
      },
      {
        actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
        resources = [aws_kms_key.main.arn]
      },
      {
        # Delivery OTP emails (SES API v2 SendEmail, simple content), only as the sender identity (and, in the
        # sandbox, to the verified recipients). Without a sender the statement names none and grants nothing.
        actions   = ["ses:SendEmail"]
        resources = length(local.otp_ses_identity_arns) > 0 ? local.otp_ses_identity_arns : ["arn:${local.partition}:ses:${local.region}:${local.account_id}:identity/none"]
      },
    ]
    # Customer email through SES, SMS through SNS.
    "notification-service" = [
      {
        # Without a domain there is no SES identity; the statement then names none and grants nothing.
        actions   = ["ses:SendEmail", "ses:SendRawEmail"]
        resources = length(aws_sesv2_email_identity.domain) > 0 ? [aws_sesv2_email_identity.domain[0].arn] : ["arn:${local.partition}:ses:${local.region}:${local.account_id}:identity/none"]
      },
      {
        # SMS publishes to a phone number, which has no ARN; deny topic publishing below.
        actions   = ["sns:Publish"]
        resources = ["*"]
      },
    ]
  }
}

data "aws_iam_policy_document" "service" {
  for_each = local.service_policies

  dynamic "statement" {
    for_each = each.value
    content {
      actions   = statement.value.actions
      resources = statement.value.resources
    }
  }

  dynamic "statement" {
    for_each = each.key == "notification-service" ? [1] : []
    content {
      # SMS only: publishing to any SNS topic is refused.
      effect    = "Deny"
      actions   = ["sns:Publish"]
      resources = ["arn:${local.partition}:sns:*:*:*"]
    }
  }
}

resource "aws_iam_role" "service" {
  for_each = local.service_policies

  name               = "${local.name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
}

resource "aws_iam_role_policy" "service" {
  for_each = local.service_policies

  name   = "service-access"
  role   = aws_iam_role.service[each.key].id
  policy = data.aws_iam_policy_document.service[each.key].json
}

resource "aws_eks_pod_identity_association" "service" {
  for_each = local.service_policies

  cluster_name    = module.eks.cluster_name
  namespace       = local.namespace
  service_account = each.key
  role_arn        = aws_iam_role.service[each.key].arn
}
