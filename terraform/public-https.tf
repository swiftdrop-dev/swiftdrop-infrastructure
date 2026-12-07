# HTTPS without CloudFront or a domain (var.public_https): Elastic IPs for the Traefik NLB. The Service in
# helm/platform (Traefik) names them; the AWS Load Balancer Controller attaches one per public subnet.
# Keyed by Availability Zone, so adding an AZ later never moves the first address (the app host).

locals {
  public_https_subnets = var.public_https.enabled ? {
    for az in var.public_https.azs : az => module.vpc.public_subnets[index(module.vpc.azs, az)]
  } : {}
  public_https_host = var.public_https.enabled ? "${replace(aws_eip.ingress[var.public_https.azs[0]].public_ip, ".", "-")}.sslip.io" : ""
  # The ALB Ingress stays until the HTTPS path is verified (public_https.keep_alb), then goes.
  alb_ingress_enabled = !var.public_https.enabled || var.public_https.keep_alb
}

resource "aws_eip" "ingress" {
  for_each = local.public_https_subnets

  domain = "vpc"
  tags   = { Name = "${local.name}-ingress-${each.key}" }
}
