# Secrets Manager holds every credential; External Secrets syncs them into Kubernetes Secrets.
# Generated values are stored in the Terraform state, which is encrypted with KMS in the state bucket.
#
#   swiftdrop/db/<service>            username, password, host, port, dbname (one Postgres role per service)
#   swiftdrop/mq/<service>            username, password (one broker user per AMQP client)
#   swiftdrop/mq/admin                broker admin, used only by the mq-bootstrap Job
#   swiftdrop/jwt                     JWT_SECRET (api-gateway, every service validating tokens)
#   swiftdrop/dispatch-service-token  DISPATCH_SERVICE_TOKEN (dispatch, courier)
#   swiftdrop/gateway-service-token   GATEWAY_SERVICE_TOKEN (api-gateway, auth-service: token-state checks)
#   swiftdrop/parcel-otp              PARCEL_OTP_HMAC_SECRET
#   swiftdrop/merchant-webhook-key    MERCHANT_WEBHOOK_ENCRYPTION_KEY (AES-256, base64)
#   swiftdrop/google-oauth            GOOGLE_CLIENT_ID
#   swiftdrop/gemini                  GEMINI_API_KEY (optional)
#   swiftdrop/cloudinary              CLOUDINARY_* (until parcel-service stores photos in S3)
#   swiftdrop/cache-auth              Valkey AUTH token
# The Aurora master password is RDS-managed (and rotated) in its own secret.

locals {
  secret_recovery_days = var.force_destroy ? 0 : 7
}

resource "random_password" "db" {
  for_each = local.db_services
  length   = 32
  special  = false
}

resource "aws_secretsmanager_secret" "db" {
  for_each = local.db_services

  name                    = "${var.project}/db/${each.key}"
  description             = "Aurora login for ${each.key} (owns database ${each.value.database} only)"
  kms_key_id              = aws_kms_key.main.arn
  recovery_window_in_days = local.secret_recovery_days
}

resource "aws_secretsmanager_secret_version" "db" {
  for_each = local.db_services

  secret_id = aws_secretsmanager_secret.db[each.key].id
  secret_string = jsonencode({
    username = local.service_user[each.key]
    password = random_password.db[each.key].result
    host     = local.db_writer_endpoint
    port     = 5432
    dbname   = each.value.database
  })
}

resource "random_password" "mq" {
  for_each = local.mq_services
  length   = 32
  special  = false
}

resource "aws_secretsmanager_secret" "mq" {
  for_each = local.mq_services

  name                    = "${var.project}/mq/${each.key}"
  description             = "Amazon MQ user for ${each.key}"
  kms_key_id              = aws_kms_key.main.arn
  recovery_window_in_days = local.secret_recovery_days
}

resource "aws_secretsmanager_secret_version" "mq" {
  for_each = local.mq_services

  secret_id = aws_secretsmanager_secret.mq[each.key].id
  secret_string = jsonencode({
    username = local.service_user[each.key]
    password = random_password.mq[each.key].result
  })
}

resource "random_password" "jwt" {
  length  = 64
  special = false
}

resource "random_password" "dispatch_service_token" {
  length  = 48
  special = false
}

# api-gateway presents it to auth-service's /internal/users/{id}/token-state (revoked-token check, D25).
resource "random_password" "gateway_service_token" {
  length  = 48
  special = false
}

resource "random_password" "parcel_otp_hmac" {
  length  = 64
  special = false
}

# AES-256 key for merchant webhook signing secrets at rest; merchant-service accepts base64.
resource "random_bytes" "merchant_webhook_key" {
  length = 32
}

locals {
  app_secrets = {
    "mq/admin" = {
      description = "Amazon MQ admin, used only by the mq-bootstrap Job"
      value       = jsonencode({ username = "swiftdrop_admin", password = random_password.mq_admin.result })
    }
    "jwt" = {
      description = "JWT signing key (HMAC-SHA)"
      value       = jsonencode({ JWT_SECRET = random_password.jwt.result })
    }
    "dispatch-service-token" = {
      description = "Service token dispatch-service uses to call courier-service"
      value       = jsonencode({ DISPATCH_SERVICE_TOKEN = random_password.dispatch_service_token.result })
    }
    "gateway-service-token" = {
      description = "Service token api-gateway uses to read token state from auth-service"
      value       = jsonencode({ GATEWAY_SERVICE_TOKEN = random_password.gateway_service_token.result })
    }
    "parcel-otp" = {
      description = "HMAC key for delivery OTP codes"
      value       = jsonencode({ PARCEL_OTP_HMAC_SECRET = coalesce(var.parcel_otp_hmac_secret, random_password.parcel_otp_hmac.result) })
    }
    "merchant-webhook-key" = {
      description = "AES-256 key encrypting merchant webhook secrets"
      value       = jsonencode({ MERCHANT_WEBHOOK_ENCRYPTION_KEY = coalesce(var.merchant_webhook_encryption_key, random_bytes.merchant_webhook_key.base64) })
    }
    "google-oauth" = {
      description = "Google OAuth client"
      value       = jsonencode({ GOOGLE_CLIENT_ID = var.google_client_id })
    }
    "gemini" = {
      description = "Gemini API key for the api-gateway assistant"
      value       = jsonencode({ GEMINI_API_KEY = var.gemini_api_key })
    }
    "cloudinary" = {
      description = "Cloudinary account for proof-of-delivery photos"
      value = jsonencode({
        CLOUDINARY_CLOUD_NAME = var.cloudinary.cloud_name
        CLOUDINARY_API_KEY    = var.cloudinary.api_key
        CLOUDINARY_API_SECRET = var.cloudinary.api_secret
      })
    }
    "cache-auth" = {
      description = "Valkey AUTH token"
      value = jsonencode({
        AUTH_TOKEN = random_password.cache_auth.result
        host       = aws_elasticache_replication_group.cache.primary_endpoint_address
        port       = 6379
      })
    }
  }
}

# Iterate over the names only: some values are sensitive, and for_each may not be.
resource "aws_secretsmanager_secret" "app" {
  for_each = toset(keys(local.app_secrets))

  name                    = "${var.project}/${each.key}"
  description             = local.app_secrets[each.key].description
  kms_key_id              = aws_kms_key.main.arn
  recovery_window_in_days = local.secret_recovery_days
}

resource "aws_secretsmanager_secret_version" "app" {
  for_each = toset(keys(local.app_secrets))

  secret_id     = aws_secretsmanager_secret.app[each.key].id
  secret_string = local.app_secrets[each.key].value
}
