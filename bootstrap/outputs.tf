output "state_bucket" {
  description = "Put this in terraform/backend.hcl as bucket."
  value       = aws_s3_bucket.state.id
}

output "lock_table" {
  description = "Put this in terraform/backend.hcl as dynamodb_table."
  value       = aws_dynamodb_table.locks.name
}

output "state_kms_key_arn" {
  description = "Put this in terraform/backend.hcl as kms_key_id."
  value       = aws_kms_key.state.arn
}

output "region" {
  value = var.region
}

output "hosted_zone_id" {
  value = var.create_hosted_zone ? aws_route53_zone.public[0].zone_id : null
}

output "name_servers" {
  description = "Set these as the domain's NS records at the registrar (or in the parent zone) before the main apply."
  value       = var.create_hosted_zone ? aws_route53_zone.public[0].name_servers : []
}
