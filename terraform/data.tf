# All state lives in managed services in the private data subnets, Multi-AZ and encrypted.
# Nothing stateful runs in the cluster.

# ---------------------------------------------------------------------------------------------------
# Aurora PostgreSQL: one cluster, one database and one login role per service.
# Databases and roles are created inside the cluster by the swiftdrop chart's db-bootstrap Job
# (Terraform has no network path to the private endpoint).
# ---------------------------------------------------------------------------------------------------

resource "aws_db_subnet_group" "aurora" {
  name       = "${local.name}-aurora"
  subnet_ids = module.vpc.database_subnets
}

locals {
  aurora_major = split(".", var.aurora_engine_version)[0]
}

resource "aws_rds_cluster_parameter_group" "aurora" {
  count = var.database_mode == "aurora" ? 1 : 0

  name        = "${local.name}-aurora-pg${local.aurora_major}"
  family      = "aurora-postgresql${local.aurora_major}"
  description = "SwiftDrop Aurora PostgreSQL ${local.aurora_major}: TLS only, connection and slow-query logging"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name = "log_connections"
    # PostgreSQL 18 takes the connection stages to log; these three are what "on" meant before.
    value = "receipt,authentication,authorization"
  }
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }
}

module "aurora" {
  count   = var.database_mode == "aurora" ? 1 : 0
  source  = "terraform-aws-modules/rds-aurora/aws"
  version = "10.4.2"

  name           = "${local.name}-aurora"
  engine         = "aurora-postgresql"
  engine_version = var.aurora_engine_version

  # High availability: writer plus one reader in another AZ; Aurora fails over automatically.
  # Lean: writer only (a failure means Aurora recreates the instance, several minutes of downtime).
  instance_class = var.aurora_instance_class
  instances      = var.high_availability ? { one = {}, two = {} } : { one = {} }

  vpc_id                 = module.vpc.vpc_id
  db_subnet_group_name   = aws_db_subnet_group.aurora.name
  create_security_group  = false
  vpc_security_group_ids = [aws_security_group.aurora.id]

  master_username                                        = "swiftdrop_admin"
  manage_master_user_password                            = true
  master_user_secret_kms_key_id                          = aws_kms_key.main.arn
  manage_master_user_password_rotation                   = true
  master_user_password_rotation_automatically_after_days = 30

  storage_encrypted = true
  kms_key_id        = aws_kms_key.main.arn

  db_cluster_parameter_group_name   = aws_rds_cluster_parameter_group.aurora[0].name
  create_db_cluster_parameter_group = false

  backup_retention_period = 7
  preferred_backup_window = "18:00-19:00"
  copy_tags_to_snapshot   = true

  enabled_cloudwatch_logs_exports        = ["postgresql"]
  cloudwatch_log_group_retention_in_days = var.log_retention_days
  cloudwatch_log_group_kms_key_id        = aws_kms_key.main.arn

  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.main.arn

  # Short-lived demo stack: tear down without a final snapshot.
  deletion_protection = false
  skip_final_snapshot = true
  apply_immediately   = true
}

# ---------------------------------------------------------------------------------------------------
# Amazon MQ for RabbitMQ: 3-node cluster across the three AZs, private AMQPS only.
# Amazon MQ accepts one user through its API (the admin below). Per-service users are created over the
# management API by the swiftdrop chart's mq-bootstrap Job.
# ---------------------------------------------------------------------------------------------------

resource "random_password" "mq_admin" {
  length  = 32
  special = false
}

resource "aws_mq_broker" "rabbitmq" {
  #checkov:skip=CKV_AWS_209:Amazon MQ for RabbitMQ does not support customer managed KMS keys (ActiveMQ only)
  broker_name        = local.name
  engine_type        = "RabbitMQ"
  engine_version     = var.mq_engine_version
  host_instance_type = var.mq_instance_type
  # High availability: a three-node cluster across AZs. Lean: a single broker in one data subnet.
  deployment_mode = var.high_availability ? "CLUSTER_MULTI_AZ" : "SINGLE_INSTANCE"

  publicly_accessible        = false
  subnet_ids                 = var.high_availability ? module.vpc.database_subnets : [module.vpc.database_subnets[0]]
  security_groups            = [aws_security_group.mq.id]
  auto_minor_version_upgrade = true
  apply_immediately          = true

  user {
    username = "swiftdrop_admin"
    password = random_password.mq_admin.result
  }

  logs {
    general = true
  }

  maintenance_window_start_time {
    day_of_week = "SUNDAY"
    time_of_day = "18:00"
    time_zone   = "UTC"
  }
}

# ---------------------------------------------------------------------------------------------------
# ElastiCache (Valkey): primary + replica, TLS and AUTH. For gateway rate limits, OTP codes and the
# courier location cache once the services adopt it (see README, application changes).
# ---------------------------------------------------------------------------------------------------

resource "aws_elasticache_subnet_group" "cache" {
  name       = "${local.name}-cache"
  subnet_ids = module.vpc.database_subnets
}

resource "random_password" "cache_auth" {
  length  = 48
  special = false
}

resource "aws_elasticache_replication_group" "cache" {
  replication_group_id = "${local.name}-cache"
  description          = "SwiftDrop rate limits, OTP codes and location cache"

  engine               = "valkey"
  engine_version       = var.cache_engine_version
  node_type            = var.cache_node_type
  parameter_group_name = "default.valkey${split(".", var.cache_engine_version)[0]}"
  port                 = 6379

  # High availability: primary plus a replica in another AZ. Lean: primary only.
  num_cache_clusters         = var.high_availability ? 2 : 1
  automatic_failover_enabled = var.high_availability
  multi_az_enabled           = var.high_availability

  subnet_group_name  = aws_elasticache_subnet_group.cache.name
  security_group_ids = [aws_security_group.cache.id]

  at_rest_encryption_enabled = true
  kms_key_id                 = aws_kms_key.main.arn
  transit_encryption_enabled = true
  auth_token                 = random_password.cache_auth.result

  snapshot_retention_limit   = 1
  auto_minor_version_upgrade = true
  apply_immediately          = true
}

# ---------------------------------------------------------------------------------------------------
# S3 buckets
# ---------------------------------------------------------------------------------------------------

# Proof-of-delivery photos and receipts: private, SSE-KMS, versioned. Browsers upload and download
# with 10-minute presigned URLs issued by parcel-service.
resource "aws_s3_bucket" "pod" {
  bucket        = "${var.project}-pod-${local.account_id}"
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_server_side_encryption_configuration" "pod" {
  bucket = aws_s3_bucket.pod.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.main.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "pod" {
  bucket = aws_s3_bucket.pod.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_cors_configuration" "pod" {
  bucket = aws_s3_bucket.pod.id
  cors_rule {
    allowed_methods = ["GET", "PUT"]
    allowed_origins = ["https://${local.app_host}"]
    allowed_headers = ["*"]
    expose_headers  = ["ETag"]
    max_age_seconds = 600
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "pod" {
  bucket = aws_s3_bucket.pod.id
  rule {
    id     = "expire-old-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

# Access logs (ALB, CloudFront), CloudTrail and AWS Config. SSE-S3: ALB log delivery supports nothing else.
resource "aws_s3_bucket" "logs" {
  #checkov:skip=CKV_AWS_18:This is the access-log destination; it cannot log to itself
  #checkov:skip=CKV_AWS_21:Log bucket: objects expire after 30 days, versioning adds nothing
  #checkov:skip=CKV_AWS_145:ALB access logs only support SSE-S3, not SSE-KMS
  bucket        = "${var.project}-logs-${local.account_id}"
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# CloudFront standard logging writes with an ACL grant to its log-delivery account.
resource "aws_s3_bucket_ownership_controls" "logs" {
  #checkov:skip=CKV2_AWS_65:CloudFront standard logging writes with ACLs, so ACLs must stay enabled here
  bucket = aws_s3_bucket.logs.id
  rule {
    object_ownership = "BucketOwnerPreferred"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id
  rule {
    id     = "expire-logs"
    status = "Enabled"
    filter {}
    expiration {
      days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_elb_service_account" "current" {}

data "aws_iam_policy_document" "logs_bucket" {
  source_policy_documents = [data.aws_iam_policy_document.tls_only["logs"].json]

  statement {
    sid       = "AlbAccessLogs"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/alb/AWSLogs/${local.account_id}/*"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.current.arn]
    }
  }

  statement {
    sid       = "CloudTrailAclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.logs.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com", "config.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid       = "CloudTrailWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/cloudtrail/AWSLogs/${local.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid       = "ConfigList"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.logs.arn]
    principals {
      type        = "Service"
      identifiers = ["config.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid       = "ConfigWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/config/AWSLogs/${local.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["config.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_s3_bucket_policy" "logs" {
  bucket     = aws_s3_bucket.logs.id
  policy     = data.aws_iam_policy_document.logs_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.all]
}

resource "aws_s3_bucket_policy" "pod" {
  bucket     = aws_s3_bucket.pod.id
  policy     = data.aws_iam_policy_document.tls_only["pod"].json
  depends_on = [aws_s3_bucket_public_access_block.all]
}

# Every bucket: no public access, TLS only.
locals {
  buckets = {
    pod      = aws_s3_bucket.pod
    logs     = aws_s3_bucket.logs
    frontend = aws_s3_bucket.frontend
  }
}

resource "aws_s3_bucket_public_access_block" "all" {
  for_each = local.buckets

  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "tls_only" {
  for_each = local.buckets

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [each.value.arn, "${each.value.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}
