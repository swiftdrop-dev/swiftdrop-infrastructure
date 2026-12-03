# The public zone is created by bootstrap/ (and delegated at the registrar) before this stack runs.
data "aws_route53_zone" "public" {
  name         = var.hosted_zone_name
  private_zone = false
}

# app.<domain>: CloudFront, so the certificate must live in us-east-1.
resource "aws_acm_certificate" "app" {
  provider          = aws.us_east_1
  domain_name       = local.app_host
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

# api.<domain>: the regional ALB created by the AWS Load Balancer Controller.
resource "aws_acm_certificate" "api" {
  domain_name       = local.api_host
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

locals {
  certificate_validation_records = merge(
    { for o in aws_acm_certificate.app.domain_validation_options : "app-${o.domain_name}" => o },
    { for o in aws_acm_certificate.api.domain_validation_options : "api-${o.domain_name}" => o },
  )
}

resource "aws_route53_record" "certificate_validation" {
  for_each = local.certificate_validation_records

  zone_id         = data.aws_route53_zone.public.zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 60
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "app" {
  provider                = aws.us_east_1
  certificate_arn         = aws_acm_certificate.app.arn
  validation_record_fqdns = [for k, r in aws_route53_record.certificate_validation : r.fqdn if startswith(k, "app-")]
}

resource "aws_acm_certificate_validation" "api" {
  certificate_arn         = aws_acm_certificate.api.arn
  validation_record_fqdns = [for k, r in aws_route53_record.certificate_validation : r.fqdn if startswith(k, "api-")]
}

# app.<domain> -> CloudFront. api.<domain> is written by ExternalDNS from the Ingress.
resource "aws_route53_record" "app" {
  for_each = toset(["A", "AAAA"])

  zone_id = data.aws_route53_zone.public.zone_id
  name    = local.app_host
  type    = each.value

  alias {
    name                   = aws_cloudfront_distribution.app.domain_name
    zone_id                = aws_cloudfront_distribution.app.hosted_zone_id
    evaluate_target_health = false
  }
}
