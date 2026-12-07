data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  #checkov:skip=CKV_AWS_394:Only the first three AZs are used (slice), so a new AZ does not change the set
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  name       = "${var.project}-${var.environment}"
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region

  azs = slice(data.aws_availability_zones.available.names, 0, 3)

  # 10.0.0.0/16 -> public 10.0.0-2.0/24, app 10.0.16/32/48.0/20, data 10.0.64-66.0/24
  public_subnets = [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, i)]
  app_subnets    = [for i in range(3) : cidrsubnet(var.vpc_cidr, 4, i + 1)]
  data_subnets   = [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, 64 + i)]

  # Hostnames with a custom domain. Without one the app host is CloudFront's own domain and there
  # is no public API host (the API is only reachable through CloudFront /api/*).
  domain_app_host = "${var.app_subdomain}.${var.hosted_zone_name}"
  domain_api_host = "${var.api_subdomain}.${var.hosted_zone_name}"
  app_host = (var.use_custom_domain ? local.domain_app_host
    : var.enable_cloudfront ? aws_cloudfront_distribution.app[0].domain_name
    : var.public_https.enabled ? local.public_https_host
  : length(data.aws_lb.api) > 0 ? data.aws_lb.api[0].dns_name : "")
  api_host = var.use_custom_domain ? local.domain_api_host : ""
  # Without CloudFront and a domain there is no certificate: the ALB serves plain HTTP (stopgap).
  app_scheme = var.use_custom_domain || var.enable_cloudfront || var.public_https.enabled ? "https" : "http"
  # Without a domain the API origin exists only after the Ingress created the ALB (api_origin_ready).
  api_origin_enabled = var.use_custom_domain || var.api_origin_ready
  # ALB placement: public subnets when internet-facing, the app subnets when internal.
  alb_internal     = !var.use_custom_domain && var.enable_cloudfront
  alb_source_cidrs = local.alb_internal ? local.app_subnets : local.public_subnets

  namespace = "swiftdrop"
  # Kubernetes group of the CI deploy role (eks.tf access entry, bound in helm/platform ci-rbac.yaml).
  ci_deployers_group = "swiftdrop:ci-deployers"

  tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
    Repository  = "${var.github_org}/${var.github_infra_repo}"
  }

  # The application catalogue: one entry per Spring Boot service. Database names are the ones the
  # services already use (and that the Neon dumps restore into). `mq` marks AMQP clients, each of
  # which gets its own broker user.
  services = {
    "api-gateway"          = { port = 8080, database = null, mq = false }
    "auth-service"         = { port = 8081, database = "auth_db", mq = false }
    "parcel-service"       = { port = 8082, database = "parcel_db", mq = true }
    "pricing-service"      = { port = 8083, database = "pricing_db", mq = false }
    "merchant-service"     = { port = 8084, database = "merchantdb", mq = true }
    "dispatch-service"     = { port = 8085, database = "dispatcherdb", mq = true }
    "courier-service"      = { port = 8086, database = "courier_db", mq = false }
    "tracking-service"     = { port = 8087, database = "tracking_db", mq = true }
    "notification-service" = { port = 8088, database = "notification_db", mq = true }
    "webhook-service"      = { port = 8089, database = null, mq = false }
    "reporting-service"    = { port = 8090, database = null, mq = false }
  }

  db_services = { for name, svc in local.services : name => svc if svc.database != null }
  mq_services = { for name, svc in local.services : name => svc if svc.mq }

  # Postgres role / broker user per service, e.g. parcel_service
  service_user = { for name, _ in local.services : name => replace(name, "-", "_") }

  # Images pushed by CI. The frontend repository serves the optional in-cluster nginx (the SPA is
  # normally served from S3 + CloudFront).
  ecr_repositories = concat(keys(local.services), ["frontend"])

  # Dead-letter queues the services declare; each gets a depth alarm.
  dead_letter_queues = [
    "dispatch.parcel-created.dlq",
    "dispatch.parcel-status.dlq",
    "merchant.webhook.dlq",
    "notification.lifecycle.dlq",
    "parcel.dispatch-events.dlq",
    "tracking.lifecycle.dlq",
  ]
}
