# Detective controls: CloudTrail (always), GuardDuty, AWS Config and Security Hub (each switchable,
# because they are account-wide and may already be managed by an organization).

resource "aws_cloudtrail" "main" {
  #checkov:skip=CKV_AWS_67:Single-Region by design: the Free account plan rejects multi-Region trails and the SCP denies other Regions; global events are recorded
  name           = local.name
  s3_bucket_name = aws_s3_bucket.logs.id
  s3_key_prefix  = "cloudtrail"
  kms_key_id     = aws_kms_key.main.arn
  # Single-Region: the Free account plan rejects multi-Region features, and the SCP denies every other
  # Region anyway. Global service events (IAM, STS, CloudFront) are still recorded here.
  is_multi_region_trail         = false
  include_global_service_events = true
  enable_log_file_validation    = true

  depends_on = [aws_s3_bucket_policy.logs]
}

# ---------------------------------------------------------------------------------------------------
# GuardDuty with EKS audit-log and runtime monitoring (the runtime agent is managed by GuardDuty).
# ---------------------------------------------------------------------------------------------------

resource "aws_guardduty_detector" "main" {
  count  = var.enable_guardduty ? 1 : 0
  enable = true
}

resource "aws_guardduty_detector_feature" "eks_audit_logs" {
  count       = var.enable_guardduty ? 1 : 0
  detector_id = aws_guardduty_detector.main[0].id
  name        = "EKS_AUDIT_LOGS"
  status      = "ENABLED"
}

resource "aws_guardduty_detector_feature" "runtime_monitoring" {
  count       = var.enable_guardduty ? 1 : 0
  detector_id = aws_guardduty_detector.main[0].id
  name        = "RUNTIME_MONITORING"
  status      = "ENABLED"

  additional_configuration {
    name   = "EKS_ADDON_MANAGEMENT"
    status = "ENABLED"
  }
}

resource "aws_guardduty_detector_feature" "s3_data_events" {
  count       = var.enable_guardduty ? 1 : 0
  detector_id = aws_guardduty_detector.main[0].id
  name        = "S3_DATA_EVENTS"
  status      = "ENABLED"
}

# ---------------------------------------------------------------------------------------------------
# AWS Config: records resources and evaluates the EKS, S3 and RDS managed rules.
# ---------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "config_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["config.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "config" {
  count              = var.enable_aws_config ? 1 : 0
  name               = "${local.name}-aws-config"
  assume_role_policy = data.aws_iam_policy_document.config_assume.json
}

resource "aws_iam_role_policy_attachment" "config" {
  count      = var.enable_aws_config ? 1 : 0
  role       = aws_iam_role.config[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWS_ConfigRole"
}

resource "aws_config_configuration_recorder" "main" {
  count    = var.enable_aws_config ? 1 : 0
  name     = local.name
  role_arn = aws_iam_role.config[0].arn

  # All types, or only those the managed rules below evaluate. Each recorded change is billed and pod
  # ENIs churn constantly on EKS, so the lean profile records the rule targets only.
  recording_group {
    all_supported                 = var.config_record_all_resources
    include_global_resource_types = var.config_record_all_resources
    resource_types = var.config_record_all_resources ? null : [
      "AWS::EKS::Cluster",
      "AWS::S3::Bucket",
      "AWS::RDS::DBCluster",
      "AWS::RDS::DBInstance",
      "AWS::EC2::VPC",
      "AWS::EC2::SecurityGroup",
      "AWS::CloudTrail::Trail",
      "AWS::KMS::Key",
    ]

    dynamic "recording_strategy" {
      for_each = var.config_record_all_resources ? [] : [1]
      content {
        use_only = "INCLUSION_BY_RESOURCE_TYPES"
      }
    }
  }
}

resource "aws_config_delivery_channel" "main" {
  count          = var.enable_aws_config ? 1 : 0
  name           = local.name
  s3_bucket_name = aws_s3_bucket.logs.id
  s3_key_prefix  = "config"

  depends_on = [aws_config_configuration_recorder.main, aws_s3_bucket_policy.logs]
}

resource "aws_config_configuration_recorder_status" "main" {
  count      = var.enable_aws_config ? 1 : 0
  name       = aws_config_configuration_recorder.main[0].name
  is_enabled = true

  depends_on = [aws_config_delivery_channel.main]
}

locals {
  # EKS_ENDPOINT_NO_PUBLIC_ACCESS is expected to report NON_COMPLIANT: the public endpoint is kept,
  # restricted to admin_cidrs, so kubectl works from a laptop.
  config_rules = var.enable_aws_config ? toset([
    "EKS_CLUSTER_SECRETS_ENCRYPTED",
    "EKS_ENDPOINT_NO_PUBLIC_ACCESS",
    "EKS_CLUSTER_LOGGING_ENABLED",
    "S3_BUCKET_SSL_REQUESTS_ONLY",
    "S3_BUCKET_LEVEL_PUBLIC_ACCESS_PROHIBITED",
    "S3_BUCKET_SERVER_SIDE_ENCRYPTION_ENABLED",
    "RDS_STORAGE_ENCRYPTED",
    "RDS_CLUSTER_DELETION_PROTECTION_ENABLED",
    "CLOUD_TRAIL_ENABLED",
    "VPC_FLOW_LOGS_ENABLED",
  ]) : toset([])
}

resource "aws_config_config_rule" "managed" {
  for_each = local.config_rules

  name = lower(replace(each.value, "_", "-"))
  source {
    owner             = "AWS"
    source_identifier = each.value
  }

  depends_on = [aws_config_configuration_recorder.main]
}

# ---------------------------------------------------------------------------------------------------
# Security Hub: AWS Foundational Security Best Practices.
# ---------------------------------------------------------------------------------------------------

resource "aws_securityhub_account" "main" {
  count                    = var.enable_security_hub ? 1 : 0
  enable_default_standards = false
}

resource "aws_securityhub_standards_subscription" "fsbp" {
  count         = var.enable_security_hub ? 1 : 0
  standards_arn = "arn:${local.partition}:securityhub:${local.region}::standards/aws-foundational-security-best-practices/v/1.0.0"

  depends_on = [aws_securityhub_account.main]
}
