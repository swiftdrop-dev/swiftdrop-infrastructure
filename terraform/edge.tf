# app.<domain>: CloudFront in front of the S3 frontend (default) and the ALB (/api/*), behind WAF.
# api.<domain>: merchants reach the ALB directly, behind the regional WAF.

# ---------------------------------------------------------------------------------------------------
# Frontend bucket: private, read only by this distribution through Origin Access Control.
# SSE-S3, because these are public static assets (and OAC with SSE-KMS would tie the key policy to
# the distribution).
# ---------------------------------------------------------------------------------------------------

resource "aws_s3_bucket" "frontend" {
  #checkov:skip=CKV_AWS_145:Public SPA assets served through CloudFront OAC; SSE-S3 is sufficient
  bucket        = "${var.project}-frontend-${local.account_id}"
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_server_side_encryption_configuration" "frontend" {
  bucket = aws_s3_bucket.frontend.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "frontend" {
  bucket = aws_s3_bucket.frontend.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "frontend" {
  bucket = aws_s3_bucket.frontend.id
  rule {
    id     = "expire-replaced-builds"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "aws_cloudfront_origin_access_control" "frontend" {
  name                              = "${local.name}-frontend"
  description                       = "CloudFront reads the SwiftDrop frontend bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

data "aws_iam_policy_document" "frontend_bucket" {
  source_policy_documents = [data.aws_iam_policy_document.tls_only["frontend"].json]

  dynamic "statement" {
    for_each = var.enable_cloudfront ? [1] : []
    content {
      sid       = "CloudFrontRead"
      actions   = ["s3:GetObject"]
      resources = ["${aws_s3_bucket.frontend.arn}/*"]
      principals {
        type        = "Service"
        identifiers = ["cloudfront.amazonaws.com"]
      }
      condition {
        test     = "StringEquals"
        variable = "AWS:SourceArn"
        values   = aws_cloudfront_distribution.app[*].arn
      }
    }
  }
}

resource "aws_s3_bucket_policy" "frontend" {
  bucket     = aws_s3_bucket.frontend.id
  policy     = data.aws_iam_policy_document.frontend_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.all]
}

# ---------------------------------------------------------------------------------------------------
# CloudFront
# ---------------------------------------------------------------------------------------------------

# AWS managed policy IDs (stable, documented by CloudFront).
locals {
  cache_policy_caching_optimized   = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  cache_policy_caching_disabled    = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
  origin_request_all_except_host   = "b689b0a8-53d0-40ab-baf2-68738e2966ac"
  response_headers_security_policy = "67f7725c-6f97-4210-82d7-5512b31e9d03"

  frontend_origin_id = "frontend-s3"
  api_origin_id      = "api-alb"
}

# CloudFront adds this header on its way to the ALB. The regional WAF trusts the CloudFront edge's
# own per-client rate limiting for requests that carry it, instead of rate limiting CloudFront's IPs.
# Without a custom domain: the internal ALB the Ingress created (looked up by its fixed name) and the
# CloudFront VPC origin in front of it. CloudFront places its endpoints in the ALB's private subnets;
# the ALB admits only the VPC CIDR (Ingress inbound-cidrs).
data "aws_lb" "api" {
  count = !var.use_custom_domain && var.api_origin_ready && local.alb_ingress_enabled ? 1 : 0

  name = var.alb_name
}

resource "aws_cloudfront_vpc_origin" "api" {
  count = !var.use_custom_domain && var.api_origin_ready && var.enable_cloudfront ? 1 : 0

  vpc_origin_endpoint_config {
    name                   = "${local.name}-api"
    arn                    = data.aws_lb.api[0].arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "http-only"

    origin_ssl_protocols {
      items    = ["TLSv1.2"]
      quantity = 1
    }
  }
}

resource "random_password" "origin_verify" {
  length  = 48
  special = false
}

# Client-side routes (/parcels/123) are served index.html. Only the S3 behaviour runs this, so API
# 403/404 responses reach the browser unchanged (a distribution-wide custom error page would not).
resource "aws_cloudfront_function" "spa_routing" {
  name    = "${local.name}-spa-routing"
  runtime = "cloudfront-js-2.0"
  comment = "Serve index.html for SPA routes"
  publish = true
  code    = <<-JS
    function handler(event) {
      var request = event.request;
      var lastSegment = request.uri.substring(request.uri.lastIndexOf('/') + 1);
      if (lastSegment.indexOf('.') === -1) {
        request.uri = '/index.html';
      }
      return request;
    }
  JS
}

resource "aws_cloudfront_distribution" "app" {
  count = var.enable_cloudfront ? 1 : 0

  #checkov:skip=CKV2_AWS_32:SecurityHeadersPolicy is attached through local.response_headers_security_policy
  #checkov:skip=CKV2_AWS_47:KnownBadInputs (Log4j) is in the web ACL rule list, which checkov cannot resolve
  #checkov:skip=CKV_AWS_310:Single-region demo: one S3 origin, no failover origin
  #checkov:skip=CKV_AWS_374:Public delivery app: no geo restriction by design
  enabled         = true
  is_ipv6_enabled = true
  http_version    = "http2and3"
  #checkov:skip=CKV_AWS_174:Without a custom domain the default *.cloudfront.net certificate is used; CloudFront still negotiates TLS 1.2+ with current browsers
  comment             = var.use_custom_domain ? "SwiftDrop app (${local.domain_app_host})" : "SwiftDrop app"
  aliases             = var.use_custom_domain ? [local.domain_app_host] : []
  default_root_object = "index.html"
  price_class         = "PriceClass_200"
  web_acl_id          = aws_wafv2_web_acl.cloudfront.arn

  origin {
    origin_id                = local.frontend_origin_id
    domain_name              = aws_s3_bucket.frontend.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.frontend.id
  }

  # The API origin. With a custom domain: the public ALB through api.<domain>, so TLS to the origin
  # validates against its certificate. Without one: the internal ALB through a CloudFront VPC
  # origin, over AWS's private network (the ALB has no public address). The viewer's Host header is
  # not forwarded either way.
  dynamic "origin" {
    for_each = local.api_origin_enabled ? [1] : []
    content {
      origin_id   = local.api_origin_id
      domain_name = var.use_custom_domain ? local.domain_api_host : data.aws_lb.api[0].dns_name

      dynamic "custom_origin_config" {
        for_each = var.use_custom_domain ? [1] : []
        content {
          http_port                = 80
          https_port               = 443
          origin_protocol_policy   = "https-only"
          origin_ssl_protocols     = ["TLSv1.2"]
          origin_read_timeout      = 60
          origin_keepalive_timeout = 60
        }
      }

      dynamic "vpc_origin_config" {
        for_each = var.use_custom_domain ? [] : [1]
        content {
          vpc_origin_id            = aws_cloudfront_vpc_origin.api[0].id
          origin_read_timeout      = 60
          origin_keepalive_timeout = 60
        }
      }

      custom_header {
        name  = "X-Origin-Verify"
        value = random_password.origin_verify.result
      }
    }
  }

  # SPA: hashed assets cache for a year (set by the deploy), routes rewrite to index.html.
  default_cache_behavior {
    target_origin_id           = local.frontend_origin_id
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = local.cache_policy_caching_optimized
    response_headers_policy_id = local.response_headers_security_policy

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa_routing.arn
    }
  }

  # index.html is never cached, so a deploy is visible at once.
  ordered_cache_behavior {
    path_pattern               = "/index.html"
    target_origin_id           = local.frontend_origin_id
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = local.cache_policy_caching_disabled
    response_headers_policy_id = local.response_headers_security_policy
  }

  # Same-origin API calls (no CORS) and the live-update streams (Server-Sent Events): never cached,
  # all headers, cookies and query strings forwarded. Compression stays off so events stream at once.
  dynamic "ordered_cache_behavior" {
    for_each = local.api_origin_enabled ? [1] : []
    content {
      path_pattern             = "/api/*"
      target_origin_id         = local.api_origin_id
      viewer_protocol_policy   = "https-only"
      allowed_methods          = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
      cached_methods           = ["GET", "HEAD"]
      compress                 = false
      cache_policy_id          = local.cache_policy_caching_disabled
      origin_request_policy_id = local.origin_request_all_except_host
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn            = var.use_custom_domain ? aws_acm_certificate_validation.app[0].certificate_arn : null
    ssl_support_method             = var.use_custom_domain ? "sni-only" : null
    minimum_protocol_version       = var.use_custom_domain ? "TLSv1.2_2021" : "TLSv1"
    cloudfront_default_certificate = !var.use_custom_domain
  }

  logging_config {
    bucket          = aws_s3_bucket.logs.bucket_domain_name
    prefix          = "cloudfront/"
    include_cookies = false
  }

  depends_on = [aws_s3_bucket_ownership_controls.logs]
}

# ---------------------------------------------------------------------------------------------------
# AWS WAF: same managed rules on CloudFront (us-east-1) and the ALB (regional)
# ---------------------------------------------------------------------------------------------------

locals {
  waf_managed_rule_groups = [
    # Its 8 KB body limit would block bulk booking and photo uploads: counted, not blocked.
    { name = "AWSManagedRulesCommonRuleSet", priority = 10, count_rules = ["SizeRestrictions_BODY"] },
    { name = "AWSManagedRulesKnownBadInputsRuleSet", priority = 20, count_rules = [] },
    { name = "AWSManagedRulesSQLiRuleSet", priority = 30, count_rules = [] },
    { name = "AWSManagedRulesAmazonIpReputationList", priority = 40, count_rules = [] },
  ]

  waf_rate_limit_per_ip      = 2000 # requests per 5 minutes
  waf_auth_rate_limit_per_ip = 100  # /api/v1/auth/* per 5 minutes: credential stuffing
}

resource "aws_wafv2_web_acl" "cloudfront" {
  provider = aws.us_east_1

  name        = "${local.name}-cloudfront"
  description = "SwiftDrop app on CloudFront"
  scope       = "CLOUDFRONT"

  default_action {
    allow {}
  }

  dynamic "rule" {
    for_each = local.waf_managed_rule_groups
    content {
      name     = rule.value.name
      priority = rule.value.priority
      override_action {
        none {}
      }
      statement {
        managed_rule_group_statement {
          name        = rule.value.name
          vendor_name = "AWS"
          dynamic "rule_action_override" {
            for_each = rule.value.count_rules
            content {
              name = rule_action_override.value
              action_to_use {
                count {}
              }
            }
          }
        }
      }
      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "cf-${rule.value.name}"
        sampled_requests_enabled   = true
      }
    }
  }

  rule {
    name     = "auth-rate-limit"
    priority = 1
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = local.waf_auth_rate_limit_per_ip
        aggregate_key_type = "IP"
        scope_down_statement {
          byte_match_statement {
            search_string         = "/api/v1/auth/"
            positional_constraint = "STARTS_WITH"
            field_to_match {
              uri_path {}
            }
            text_transformation {
              priority = 0
              type     = "LOWERCASE"
            }
          }
        }
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "cf-auth-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "rate-limit"
    priority = 2
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = local.waf_rate_limit_per_ip
        aggregate_key_type = "IP"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "cf-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name}-cloudfront"
    sampled_requests_enabled   = true
  }
}

resource "aws_wafv2_web_acl" "alb" {
  name        = "${local.name}-alb"
  description = "SwiftDrop API ALB, CloudFront /api traffic and the custom API domain"
  scope       = "REGIONAL"

  default_action {
    allow {}
  }

  dynamic "rule" {
    for_each = local.waf_managed_rule_groups
    content {
      name     = rule.value.name
      priority = rule.value.priority
      override_action {
        none {}
      }
      statement {
        managed_rule_group_statement {
          name        = rule.value.name
          vendor_name = "AWS"
          dynamic "rule_action_override" {
            for_each = rule.value.count_rules
            content {
              name = rule_action_override.value
              action_to_use {
                count {}
              }
            }
          }
        }
      }
      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "alb-${rule.value.name}"
        sampled_requests_enabled   = true
      }
    }
  }

  # Rate limits apply to direct callers only. Requests from CloudFront arrive from CloudFront's IPs
  # (many users per IP) and were already rate limited per real client at the edge.
  rule {
    name     = "auth-rate-limit"
    priority = 1
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = local.waf_auth_rate_limit_per_ip
        aggregate_key_type = "IP"
        scope_down_statement {
          and_statement {
            statement {
              byte_match_statement {
                search_string         = "/api/v1/auth/"
                positional_constraint = "STARTS_WITH"
                field_to_match {
                  uri_path {}
                }
                text_transformation {
                  priority = 0
                  type     = "LOWERCASE"
                }
              }
            }
            statement {
              not_statement {
                statement {
                  byte_match_statement {
                    search_string         = random_password.origin_verify.result
                    positional_constraint = "EXACTLY"
                    field_to_match {
                      single_header {
                        name = "x-origin-verify"
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "alb-auth-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "rate-limit"
    priority = 2
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = local.waf_rate_limit_per_ip
        aggregate_key_type = "IP"
        scope_down_statement {
          not_statement {
            statement {
              byte_match_statement {
                search_string         = random_password.origin_verify.result
                positional_constraint = "EXACTLY"
                field_to_match {
                  single_header {
                    name = "x-origin-verify"
                  }
                }
                text_transformation {
                  priority = 0
                  type     = "NONE"
                }
              }
            }
          }
        }
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "alb-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name}-alb"
    sampled_requests_enabled   = true
  }
}

# WAF logs (blocked and counted requests) for investigation. Log group names must start aws-waf-logs-.
resource "aws_cloudwatch_log_group" "waf_alb" {
  name              = "aws-waf-logs-${local.name}-alb"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn
}

resource "aws_wafv2_web_acl_logging_configuration" "alb" {
  resource_arn            = aws_wafv2_web_acl.alb.arn
  log_destination_configs = [aws_cloudwatch_log_group.waf_alb.arn]

  redacted_fields {
    single_header {
      name = "authorization"
    }
  }
  redacted_fields {
    single_header {
      name = "x-api-key"
    }
  }
  redacted_fields {
    single_header {
      name = "x-origin-verify"
    }
  }
}

# CloudFront web ACL logs. A CLOUDFRONT-scope ACL can only log to us-east-1. The organisation SCP
# denies KMS in us-east-1, so this group uses CloudWatch Logs' default encryption at rest
# (checkov CKV_AWS_158 is skipped for this resource only, see .checkov.yaml).
resource "aws_cloudwatch_log_group" "waf_cloudfront" {
  #checkov:skip=CKV_AWS_158:KMS is denied by the organisation SCP in us-east-1; default encryption applies.
  provider = aws.us_east_1

  name              = "aws-waf-logs-${local.name}-cloudfront"
  retention_in_days = var.log_retention_days
}

resource "aws_wafv2_web_acl_logging_configuration" "cloudfront" {
  provider = aws.us_east_1

  resource_arn            = aws_wafv2_web_acl.cloudfront.arn
  log_destination_configs = [aws_cloudwatch_log_group.waf_cloudfront.arn]

  redacted_fields {
    single_header {
      name = "authorization"
    }
  }
  redacted_fields {
    single_header {
      name = "x-api-key"
    }
  }
}
