# ---------------------------------------------------------------------------------------------------
# Placement and naming
# ---------------------------------------------------------------------------------------------------

variable "region" {
  description = "Region for everything except the CloudFront certificate and web ACL (always us-east-1)."
  type        = string
  default     = "ap-south-1"
}

variable "project" {
  description = "Name prefix for every resource."
  type        = string
  default     = "swiftdrop"
}

variable "environment" {
  description = "Environment name, used in resource names (cluster: <project>-<environment>)."
  type        = string
  default     = "prod"
}

variable "vpc_cidr" {
  description = "VPC range. Subnets are carved from it as in the architecture (public /24, app /20, data /24)."
  type        = string
  default     = "10.0.0.0/16"
}

# ---------------------------------------------------------------------------------------------------
# DNS and access
# ---------------------------------------------------------------------------------------------------

variable "use_custom_domain" {
  description = <<-EOT
    true: app.<hosted_zone_name> on CloudFront and api.<hosted_zone_name> on a public HTTPS ALB, with
    ACM certificates, Route 53 records, ExternalDNS and an SES domain identity.
    false: no domain at all. The app is served at CloudFront's own https://<id>.cloudfront.net, and
    /api/* reaches an internal ALB through a CloudFront VPC origin (private, never on the internet).
  EOT
  type        = bool
  default     = true
}

variable "enable_cloudfront" {
  description = <<-EOT
    CloudFront in front of the app. New AWS accounts may be refused CloudFront ("Your account must be
    verified before you can add new CloudFront resources") until AWS Support verifies them. Without
    CloudFront and without a custom domain, the ALB is internet-facing on plain HTTP at its AWS DNS
    name and also serves the SPA from the in-cluster frontend image: a stopgap, because no TLS
    certificate can be issued for an amazonaws.com name. Set back to true once verified.
  EOT
  type        = bool
  default     = true

  validation {
    condition     = var.enable_cloudfront || !var.use_custom_domain
    error_message = "A custom domain is served through CloudFront: enable_cloudfront must be true when use_custom_domain is true."
  }
}

variable "api_origin_ready" {
  description = "Without a custom domain: set to true once the Ingress has created the ALB (second apply). Adds the CloudFront VPC origin and /api/* route, or without CloudFront uses the ALB DNS name as the app host."
  type        = bool
  default     = false
}

variable "hosted_zone_name" {
  description = "Existing public Route 53 zone (created by bootstrap/), e.g. swiftdrop.example.com. Required when use_custom_domain is true."
  type        = string
  default     = ""

  validation {
    condition     = !var.use_custom_domain || var.hosted_zone_name != ""
    error_message = "hosted_zone_name is required when use_custom_domain is true."
  }
}

variable "app_subdomain" {
  description = "Browser hostname: <app_subdomain>.<hosted_zone_name>, served by CloudFront."
  type        = string
  default     = "app"
}

variable "api_subdomain" {
  description = "Merchant API hostname: <api_subdomain>.<hosted_zone_name>, served by the ALB."
  type        = string
  default     = "api"
}

variable "admin_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint, normally your own IP as a /32."
  type        = list(string)
  # Sensitive keeps the operator's IP out of plan output, which is public in CI logs and PR comments.
  sensitive = true

  validation {
    condition     = length(var.admin_cidrs) > 0 && !contains(var.admin_cidrs, "0.0.0.0/0")
    error_message = "Give at least one CIDR, and never 0.0.0.0/0: the EKS API endpoint must not be open to the internet."
  }
}

variable "cluster_admin_arns" {
  description = "Extra IAM principals given cluster-admin through EKS access entries. The principal running Terraform is always admin."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------------------------------
# EKS
# ---------------------------------------------------------------------------------------------------

variable "kubernetes_version" {
  description = "EKS version. Use the newest version in standard support for the region."
  type        = string
  default     = "1.37"
}

variable "system_node_instance_type" {
  type    = string
  default = "m6i.large"
}

variable "system_node_scaling" {
  description = "min, desired and max size of the system node group."
  type        = object({ min = number, desired = number, max = number })
  default     = { min = 2, desired = 2, max = 3 }
}

variable "apps_node_instance_type" {
  type    = string
  default = "m6i.xlarge"
}

variable "apps_node_scaling" {
  description = "min, desired and max size of the apps node group."
  type        = object({ min = number, desired = number, max = number })
  default     = { min = 3, desired = 3, max = 6 }
}

# ---------------------------------------------------------------------------------------------------
# Data tier
# ---------------------------------------------------------------------------------------------------

variable "aurora_engine_version" {
  description = "Aurora PostgreSQL version. 18.x matches the Neon source (PostgreSQL 18), so dumps restore without a downgrade."
  type        = string
  default     = "18.6"
}

variable "high_availability" {
  description = "true: the multi-AZ design (3 NAT gateways, Aurora writer + reader, 3-node MQ cluster, Valkey replica). false: lean demo profile with one of each."
  type        = bool
  default     = true
}

variable "enable_interface_endpoints" {
  description = "Interface VPC endpoints for ECR, STS, Secrets Manager, KMS and Logs (3 ENIs each). The S3 gateway endpoint is always created."
  type        = bool
  default     = true
}

variable "dedicated_system_nodes" {
  description = "true: a separate, tainted node group for cluster add-ons and controllers. false: one node group runs everything (fewer nodes)."
  type        = bool
  default     = true
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT for the apps node group. SPOT is about 60% cheaper; a node can be reclaimed with 2 minutes' notice."
  type        = string
  default     = "ON_DEMAND"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.node_capacity_type)
    error_message = "node_capacity_type must be ON_DEMAND or SPOT."
  }
}

variable "apps_node_instance_types" {
  description = "Instance types for the apps node group. Empty uses apps_node_instance_type; list several similar types for SPOT so capacity can be found."
  type        = list(string)
  default     = []
}

variable "database_mode" {
  description = <<-EOT
    aurora: Aurora PostgreSQL cluster (the production design).
    rds: one RDS for PostgreSQL instance. For the AWS Free plan, which only allows Aurora "express
    configuration" (IAM-token login only, which the services do not support) and Free Tier
    eligible RDS classes (db.t4g.micro). Same private subnets, KMS encryption, TLS-only access,
    RDS-managed master secret and per-service roles.
  EOT
  type        = string
  default     = "aurora"

  validation {
    condition     = contains(["aurora", "rds"], var.database_mode)
    error_message = "database_mode must be aurora or rds."
  }
}

variable "rds_instance_class" {
  description = "RDS for PostgreSQL instance class (database_mode = rds)."
  type        = string
  default     = "db.t4g.micro"
}

variable "rds_engine_version" {
  description = "RDS for PostgreSQL version (database_mode = rds). 18.x matches the Neon source."
  type        = string
  default     = "18.7"
}

variable "rds_backup_retention_days" {
  description = "Automated backup retention for RDS (database_mode = rds). The Free plan caps it."
  type        = number
  default     = 1
}

variable "aurora_instance_class" {
  type    = string
  default = "db.r6g.large"
}

variable "mq_engine_version" {
  type    = string
  default = "3.13"
}

variable "mq_instance_type" {
  type    = string
  default = "mq.m5.large"
}

variable "cache_engine_version" {
  type    = string
  default = "8.2"
}

variable "cache_node_type" {
  type    = string
  default = "cache.t4g.medium"
}

# ---------------------------------------------------------------------------------------------------
# Application secrets supplied from outside (everything else is generated)
# ---------------------------------------------------------------------------------------------------

variable "google_client_id" {
  description = "Google OAuth client ID used by auth-service. Add https://<app host> to its authorised origins."
  type        = string
  default     = ""
}

variable "gemini_api_key" {
  description = "Gemini key for the api-gateway assistant. Empty disables the assistant."
  type        = string
  default     = ""
  sensitive   = true
}

variable "cloudinary" {
  description = "Cloudinary account for proof-of-delivery photos until parcel-service has its S3 adapter."
  type        = object({ cloud_name = string, api_key = string, api_secret = string })
  default     = { cloud_name = "", api_key = "", api_secret = "" }
  sensitive   = true
}

# ---------------------------------------------------------------------------------------------------
# CI/CD
# ---------------------------------------------------------------------------------------------------

variable "github_org" {
  type    = string
  default = "swiftdrop-dev"
}

variable "github_deploy_repos" {
  description = "Repositories whose main branch may deploy (push images, helm upgrade, publish the frontend)."
  type        = list(string)
  default     = ["swiftdrop-backend", "swiftdrop-frontend"]
}

variable "github_deploy_branch" {
  type    = string
  default = "main"
}

variable "enable_ci_infra_apply" {
  description = "Create swiftdrop-ci-infra-apply: lets the infrastructure repository's production environment (manual approval) run terraform apply."
  type        = bool
  default     = true
}

variable "enable_ci_runner" {
  description = "CodeBuild-hosted GitHub Actions runner in the VPC, so the backend deploy job can reach the private EKS endpoint (codebuild.tf)."
  type        = bool
  default     = true
}

variable "github_runner_repo" {
  description = "Repository whose deploy workflow runs on the CodeBuild runner."
  type        = string
  default     = "swiftdrop-backend"
}

variable "github_infra_repo" {
  description = "Repository whose pull requests run `terraform plan` with a read-only role."
  type        = string
  default     = "swiftdrop-infrastructure"
}

variable "create_github_oidc_provider" {
  description = "Create the token.actions.githubusercontent.com provider. Set false if the account already has it."
  type        = bool
  default     = true
}

variable "state_bucket" {
  description = "Terraform state bucket (bootstrap output), so the plan role can read state."
  type        = string
}

variable "state_lock_table" {
  description = "Terraform lock table (bootstrap output)."
  type        = string
}

variable "state_kms_key_arn" {
  description = "KMS key encrypting the state (bootstrap output)."
  type        = string
}

# ---------------------------------------------------------------------------------------------------
# Observability and detective controls
# ---------------------------------------------------------------------------------------------------

variable "alarm_email" {
  description = "Receives CloudWatch alarms and the budget alert. Confirm the SNS subscription email."
  type        = string
  sensitive   = true
}

variable "monthly_budget_usd" {
  description = "AWS Budget limit. Alerts at 80% actual and 100% forecast."
  type        = number
  default     = 150
}

variable "log_retention_days" {
  type    = number
  default = 7
}

variable "alb_name" {
  description = "Name the AWS Load Balancer Controller gives the ALB (set by the Ingress)."
  type        = string
  default     = "swiftdrop-prod"
}

variable "enable_alb_alarms" {
  description = "The ALB is created by the Load Balancer Controller after the first helm install. Set true and re-apply to add its alarms."
  type        = bool
  default     = false
}

variable "enable_guardduty" {
  description = "GuardDuty with EKS audit and runtime protection. Off by default: the organisation SCP denies GuardDuty in this account."
  type        = bool
  default     = false
}

variable "enable_security_hub" {
  description = "Security Hub with the AWS Foundational Security Best Practices standard. Off by default: denied by the organisation SCP."
  type        = bool
  default     = false
}

variable "enable_aws_config" {
  description = "AWS Config recorder and the EKS/S3/RDS managed rules. Only one recorder may exist per region."
  type        = bool
  default     = true
}

variable "enable_managed_prometheus" {
  description = "Amazon Managed Service for Prometheus workspace and agentless scraper. Container Insights still covers the cluster when off."
  type        = bool
  default     = true
}

variable "config_record_all_resources" {
  description = "true: AWS Config records every supported resource type. false: only the types the managed rules evaluate (each recorded change is billed; pod ENI churn adds up)."
  type        = bool
  default     = true
}

variable "enable_managed_grafana" {
  description = "Amazon Managed Grafana workspace. Needs IAM Identity Center enabled in the account."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------------------------------
# Teardown behaviour (the stack is built for a short-lived demo)
# ---------------------------------------------------------------------------------------------------

variable "force_destroy" {
  description = "Let `terraform destroy` delete non-empty S3 buckets and ECR repositories, and skip secret recovery windows."
  type        = bool
  default     = true
}

# Keys that existing data depends on. Set them to the values the Neon-era services used, so migrated
# rows stay readable: merchant webhook endpoint secrets are AES-GCM encrypted with the webhook key,
# and pending delivery OTPs are HMACs under the OTP key. Unset (null) on a fresh install: random.
variable "merchant_webhook_encryption_key" {
  description = "Existing MERCHANT_WEBHOOK_ENCRYPTION_KEY (base64 AES-256) to keep migrated webhook secrets decryptable; null generates one"
  type        = string
  default     = null
  sensitive   = true
}

variable "parcel_otp_hmac_secret" {
  description = "Existing PARCEL_OTP_HMAC_SECRET to keep pending delivery OTPs valid after migration; null generates one"
  type        = string
  default     = null
  sensitive   = true
}

variable "ci_runner_connection_ready" {
  description = "Set to true after completing the CodeConnections GitHub handshake in the console; creates the CodeBuild runner webhook."
  type        = bool
  default     = false
}

variable "ses_sender_email" {
  description = <<-EOT
    Email address parcel-service sends delivery codes (OTP) from, as an SES email-address identity (no custom
    domain). AWS emails it a verification link; nothing is sent until it is verified. Empty: no sender, and OTP
    requests answer 503.
  EOT
  type        = string
  default     = ""
}

variable "ses_sandbox_recipients" {
  description = <<-EOT
    While SES is in the sandbox, only verified addresses receive mail: one email-address identity per demo inbox
    that should get delivery codes. Each gets a verification link. Not needed once SES production access is granted.
  EOT
  type        = list(string)
  default     = []
}

variable "public_https" {
  description = <<-EOT
    HTTPS without CloudFront or a custom domain (docs/https-fallback-no-domain.md): an internet-facing NLB on
    Elastic IPs in front of Traefik, with a Let's Encrypt certificate (cert-manager, HTTP-01) for
    <first-elastic-ip-with-dashes>.sslip.io, which becomes the app host.
    azs: the public subnets (by Availability Zone) the NLB uses, one Elastic IP each. The first AZ's Elastic IP
    names the host, so keep it first. keep_alb: keep the plain-HTTP ALB Ingress while the new path is verified.
  EOT
  type = object({
    enabled  = bool
    azs      = list(string)
    keep_alb = bool
  })
  default = { enabled = false, azs = [], keep_alb = true }

  validation {
    condition     = !var.public_https.enabled || length(var.public_https.azs) > 0
    error_message = "public_https.azs needs at least one Availability Zone when public_https is enabled."
  }
}
