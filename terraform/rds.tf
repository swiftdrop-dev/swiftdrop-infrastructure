# RDS for PostgreSQL (database_mode = "rds"): the Free plan alternative to Aurora. One instance in
# the private data subnets, reachable only from the EKS nodes (aws_security_group.aurora), encrypted
# with the main KMS key, TLS required, master password managed by RDS in Secrets Manager. The
# db-bootstrap Job creates the per-service databases and roles exactly as on Aurora.

locals {
  rds_major = split(".", var.rds_engine_version)[0]
}

resource "aws_db_parameter_group" "postgres" {
  count = var.database_mode == "rds" ? 1 : 0

  name        = "${local.name}-postgres${local.rds_major}"
  family      = "postgres${local.rds_major}"
  description = "SwiftDrop PostgreSQL ${local.rds_major}: TLS only, connection and slow-query logging"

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
  # db.t4g.micro defaults to about 80 connections; eight services with small pools, the bootstrap
  # Jobs and an operator session need a little more. Static: applied at the first boot.
  parameter {
    name         = "max_connections"
    value        = "150"
    apply_method = "pending-reboot"
  }
}

resource "aws_db_instance" "postgres" {
  #checkov:skip=CKV_AWS_157:Single-AZ on the Free plan (Multi-AZ follows high_availability)
  #checkov:skip=CKV_AWS_118:Enhanced monitoring needs a paid feature; CloudWatch metrics and logs are on
  #checkov:skip=CKV_AWS_353:Performance Insights is not available on the Free plan instance class
  #checkov:skip=CKV2_AWS_30:Query logging is on through log_min_duration_statement and log_connections
  count = var.database_mode == "rds" ? 1 : 0

  identifier     = "${local.name}-postgres"
  engine         = "postgres"
  engine_version = var.rds_engine_version
  instance_class = var.rds_instance_class

  allocated_storage     = 20
  max_allocated_storage = 50
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = aws_kms_key.main.arn

  db_subnet_group_name   = aws_db_subnet_group.aurora.name
  vpc_security_group_ids = [aws_security_group.aurora.id]
  publicly_accessible    = false
  multi_az               = var.high_availability
  parameter_group_name   = aws_db_parameter_group.postgres[0].name

  username                            = "swiftdrop_admin"
  manage_master_user_password         = true
  master_user_secret_kms_key_id       = aws_kms_key.main.arn
  iam_database_authentication_enabled = true

  backup_retention_period = var.rds_backup_retention_days
  backup_window           = "18:00-19:00"
  maintenance_window      = "sun:19:30-sun:20:30"
  copy_tags_to_snapshot   = true

  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  auto_minor_version_upgrade      = true

  # Short-lived demo stack: tear down without a final snapshot.
  deletion_protection = false
  skip_final_snapshot = true
  apply_immediately   = true
}

# One set of names for whichever engine is in use.
locals {
  db_writer_endpoint = (var.database_mode == "aurora" ? module.aurora[0].cluster_endpoint
  : aws_db_instance.postgres[0].address)
  db_reader_endpoint = (var.database_mode == "aurora" ? module.aurora[0].cluster_reader_endpoint
  : aws_db_instance.postgres[0].address)
  db_master_secret_arn = (var.database_mode == "aurora" ? module.aurora[0].cluster_master_user_secret[0].secret_arn
  : aws_db_instance.postgres[0].master_user_secret[0].secret_arn)
}
