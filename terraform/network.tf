# One VPC over three AZs with three subnet tiers. Each tier only reaches the tier next to it:
# public (ALB, NAT) -> private app (EKS nodes and pods) -> private data (Aurora, MQ, Valkey, no route out).

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = local.name
  cidr = var.vpc_cidr
  azs  = local.azs

  public_subnets   = local.public_subnets
  private_subnets  = local.app_subnets
  database_subnets = local.data_subnets

  public_subnet_names   = [for az in local.azs : "${local.name}-public-${az}"]
  private_subnet_names  = [for az in local.azs : "${local.name}-app-${az}"]
  database_subnet_names = [for az in local.azs : "${local.name}-data-${az}"]

  # The data tier has no route to the internet. Subnet groups are created by each data service.
  create_database_subnet_group           = false
  create_database_subnet_route_table     = true
  create_database_internet_gateway_route = false
  create_database_nat_gateway_route      = false

  # High availability: one NAT gateway per AZ, so losing an AZ never cuts the other two off from the
  # internet. Lean: one shared NAT gateway (an AZ outage then also stops egress from the others).
  enable_nat_gateway     = true
  single_nat_gateway     = !var.high_availability
  one_nat_gateway_per_az = var.high_availability

  enable_dns_hostnames = true
  enable_dns_support   = true

  # Nothing may use the default security group.
  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []

  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
  }
}

# VPC flow logs to CloudWatch Logs, encrypted with the platform key.
resource "aws_cloudwatch_log_group" "flow_logs" {
  name              = "/aws/vpc/${local.name}/flow-logs"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn
}

data "aws_iam_policy_document" "flow_logs_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "flow_logs" {
  name               = "${local.name}-vpc-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.flow_logs_assume.json
}

data "aws_iam_policy_document" "flow_logs" {
  statement {
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogGroups",
      "logs:DescribeLogStreams",
    ]
    resources = [
      aws_cloudwatch_log_group.flow_logs.arn,
      "${aws_cloudwatch_log_group.flow_logs.arn}:*",
    ]
  }
}

resource "aws_iam_role_policy" "flow_logs" {
  name   = "write-flow-logs"
  role   = aws_iam_role.flow_logs.id
  policy = data.aws_iam_policy_document.flow_logs.json
}

resource "aws_flow_log" "vpc" {
  vpc_id                   = module.vpc.vpc_id
  traffic_type             = "ALL"
  log_destination_type     = "cloud-watch-logs"
  log_destination          = aws_cloudwatch_log_group.flow_logs.arn
  iam_role_arn             = aws_iam_role.flow_logs.arn
  max_aggregation_interval = 60
}

# ---------------------------------------------------------------------------------------------------
# VPC endpoints: AWS API traffic stays off the NAT gateways and the internet.
# ---------------------------------------------------------------------------------------------------

resource "aws_security_group" "vpc_endpoints" {
  #checkov:skip=CKV2_AWS_5:Attached to the interface endpoints through module.vpc_endpoints
  name        = "${local.name}-vpc-endpoints"
  description = "HTTPS from inside the VPC to interface endpoints"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-vpc-endpoints" }
}

resource "aws_vpc_security_group_ingress_rule" "vpc_endpoints_https" {
  security_group_id = aws_security_group.vpc_endpoints.id
  description       = "HTTPS from the VPC"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.vpc_cidr
}

locals {
  interface_endpoint_services = var.enable_interface_endpoints ? ["ecr.api", "ecr.dkr", "sts", "secretsmanager", "kms", "logs"] : []
}

module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "6.9.0"

  vpc_id = module.vpc.vpc_id

  endpoints = merge(
    {
      s3 = {
        service         = "s3"
        service_type    = "Gateway"
        route_table_ids = concat(module.vpc.private_route_table_ids, module.vpc.database_route_table_ids)
        tags            = { Name = "${local.name}-s3" }
      }
    },
    # Interface endpoints keep AWS API traffic off the NAT gateway. Each costs an ENI per AZ, which in
    # the lean profile is more than the NAT data processing it saves, so they are optional.
    {
      for service in local.interface_endpoint_services :
      replace(service, ".", "_") => {
        service             = service
        private_dns_enabled = true
        subnet_ids          = module.vpc.private_subnets
        security_group_ids  = [aws_security_group.vpc_endpoints.id]
        tags                = { Name = "${local.name}-${service}" }
      }
    },
  )
}

# ---------------------------------------------------------------------------------------------------
# Data-tier security groups, chained by reference to the EKS node security group. Pods use VPC CNI,
# so pod traffic leaves through the node ENIs and carries the node security group.
# The ALB and its rules to the nodes are managed by the AWS Load Balancer Controller.
# ---------------------------------------------------------------------------------------------------

resource "aws_security_group" "aurora" {
  #checkov:skip=CKV2_AWS_5:Attached to the Aurora cluster through module.aurora
  name        = "${local.name}-aurora"
  description = "PostgreSQL from EKS nodes only"
  vpc_id      = module.vpc.vpc_id
  tags        = { Name = "${local.name}-aurora" }
}

resource "aws_vpc_security_group_ingress_rule" "aurora_from_nodes" {
  security_group_id            = aws_security_group.aurora.id
  description                  = "PostgreSQL from EKS nodes"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = module.eks.node_security_group_id
}

resource "aws_security_group" "mq" {
  name        = "${local.name}-mq"
  description = "AMQPS and the management API from EKS nodes only"
  vpc_id      = module.vpc.vpc_id
  tags        = { Name = "${local.name}-mq" }
}

resource "aws_vpc_security_group_ingress_rule" "mq_amqps_from_nodes" {
  security_group_id            = aws_security_group.mq.id
  description                  = "AMQPS from EKS nodes"
  ip_protocol                  = "tcp"
  from_port                    = 5671
  to_port                      = 5671
  referenced_security_group_id = module.eks.node_security_group_id
}

resource "aws_vpc_security_group_ingress_rule" "mq_console_from_nodes" {
  security_group_id            = aws_security_group.mq.id
  description                  = "RabbitMQ management API from EKS nodes (broker user bootstrap)"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = module.eks.node_security_group_id
}

resource "aws_security_group" "cache" {
  name        = "${local.name}-cache"
  description = "Valkey from EKS nodes only"
  vpc_id      = module.vpc.vpc_id
  tags        = { Name = "${local.name}-cache" }
}

resource "aws_vpc_security_group_ingress_rule" "cache_from_nodes" {
  security_group_id            = aws_security_group.cache.id
  description                  = "Valkey (TLS) from EKS nodes"
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379
  referenced_security_group_id = module.eks.node_security_group_id
}
