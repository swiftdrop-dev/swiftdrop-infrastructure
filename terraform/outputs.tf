output "region" {
  value = local.region
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${local.region} --name ${module.eks.cluster_name}"
}

output "app_url" {
  value = "${local.app_scheme}://${local.app_host}"
}

output "api_url" {
  description = "Base URL of the API (paths are /api/v1/...). Without a custom domain it is the app URL: the API is only reachable through CloudFront."
  value       = var.use_custom_domain ? "https://${local.api_host}" : "${local.app_scheme}://${local.app_host}"
}

output "ecr_registry" {
  value = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com"
}

output "ecr_repositories" {
  value = { for name, repo in aws_ecr_repository.service : name => repo.repository_url }
}

output "frontend_bucket" {
  value = aws_s3_bucket.frontend.id
}

output "cloudfront_distribution_id" {
  description = "Empty without CloudFront (enable_cloudfront = false)."
  value       = try(aws_cloudfront_distribution.app[0].id, "")
}

output "pod_bucket" {
  value = aws_s3_bucket.pod.id
}

output "aurora_writer_endpoint" {
  value = local.db_writer_endpoint
}

output "aurora_reader_endpoint" {
  value = local.db_reader_endpoint
}

output "aurora_master_secret_arn" {
  value = local.db_master_secret_arn
}

output "mq_amqps_endpoint" {
  value = aws_mq_broker.rabbitmq.instances[0].endpoints[0]
}

output "mq_console_url" {
  value = aws_mq_broker.rabbitmq.instances[0].console_url
}

output "cache_endpoint" {
  value = aws_elasticache_replication_group.cache.primary_endpoint_address
}

output "ci_deploy_role_arn" {
  description = "GitHub variable AWS_DEPLOY_ROLE_ARN in swiftdrop-backend and swiftdrop-frontend."
  value       = aws_iam_role.ci_deploy.arn
}

output "infra_plan_role_arn" {
  description = "GitHub variable AWS_PLAN_ROLE_ARN in swiftdrop-infrastructure."
  value       = aws_iam_role.infra_plan.arn
}

output "prometheus_workspace_endpoint" {
  value = var.enable_managed_prometheus ? aws_prometheus_workspace.main[0].prometheus_endpoint : ""
}

output "grafana_url" {
  value = var.enable_managed_grafana ? "https://${aws_grafana_workspace.main[0].endpoint}" : null
}

output "alarm_topic_arn" {
  value = aws_sns_topic.alarms.arn
}

locals {
  mq_host = trimsuffix(trimprefix(aws_mq_broker.rabbitmq.instances[0].endpoints[0], "amqps://"), ":5671")
}

# Written to helm/platform/values-generated.yaml by scripts/render-values.sh.
output "helm_platform_values" {
  value = yamlencode(merge(
    {
      aws-load-balancer-controller = {
        clusterName = module.eks.cluster_name
        region      = local.region
        vpcId       = module.vpc.vpc_id
      }
      external-dns = {
        enabled       = var.use_custom_domain
        domainFilters = var.use_custom_domain ? [var.hosted_zone_name] : []
        txtOwnerId    = module.eks.cluster_name
        env           = [{ name = "AWS_DEFAULT_REGION", value = local.region }]
      }
      cluster-autoscaler = {
        autoDiscovery = { clusterName = module.eks.cluster_name }
        awsRegion     = local.region
      }
    },
    {
      prometheusScraper = { enabled = var.enable_managed_prometheus }
    },
    {
      # HTTPS without CloudFront or a domain (var.public_https): Traefik behind an NLB on our Elastic IPs.
      traefik = {
        enabled = var.public_https.enabled
        service = {
          annotations = var.public_https.enabled ? {
            "service.beta.kubernetes.io/aws-load-balancer-type"            = "external"
            "service.beta.kubernetes.io/aws-load-balancer-nlb-target-type" = "ip"
            "service.beta.kubernetes.io/aws-load-balancer-scheme"          = "internet-facing"
            "service.beta.kubernetes.io/aws-load-balancer-name"            = "${local.name}-https"
            "service.beta.kubernetes.io/aws-load-balancer-subnets"         = join(",", [for az in var.public_https.azs : local.public_https_subnets[az]])
            "service.beta.kubernetes.io/aws-load-balancer-eip-allocations" = join(",", [for az in var.public_https.azs : aws_eip.ingress[az].allocation_id])
            "service.beta.kubernetes.io/aws-load-balancer-attributes"      = "load_balancing.cross_zone.enabled=true"
          } : {}
        }
        # An NLB only sends traffic to targets in its own Availability Zones.
        affinity = var.public_https.enabled ? {
          nodeAffinity = {
            requiredDuringSchedulingIgnoredDuringExecution = {
              nodeSelectorTerms = [{ matchExpressions = [{
                key = "topology.kubernetes.io/zone", operator = "In", values = var.public_https.azs
              }] }]
            }
          }
        } : {}
      }
      cert-manager = { enabled = var.public_https.enabled }
    },
    # One shared node group (dedicated_system_nodes = false) carries no taint, and its label is
    # "system", so the chart's nodeSelector still matches; the tolerations are simply unused.
  ))
}

# Written to helm/swiftdrop/values-generated.yaml by scripts/render-values.sh.
output "helm_swiftdrop_values" {
  value = local.helm_swiftdrop_values
}

output "alb_name" {
  description = "Name of the ALB the Load Balancer Controller creates for the swiftdrop Ingress"
  value       = var.alb_name
}

output "ci_infra_apply_role_arn" {
  description = "GitHub variable AWS_APPLY_ROLE_ARN in swiftdrop-infrastructure (empty when disabled)."
  value       = var.enable_ci_infra_apply ? aws_iam_role.infra_apply[0].arn : ""
}

output "helm_values_parameter" {
  description = "GitHub variable HELM_VALUES_PARAMETER in swiftdrop-backend."
  value       = aws_ssm_parameter.helm_swiftdrop_values.name
}

output "ci_runner_project" {
  description = "GitHub variable CI_RUNNER_PROJECT in swiftdrop-backend (runs-on: codebuild-<project>-<run_id>-<attempt>)."
  value       = var.enable_ci_runner ? aws_codebuild_project.ci_runner[0].name : ""
}

output "ci_runner_connection_arn" {
  description = "CodeConnections connection to complete once in the console (status starts PENDING)."
  value       = var.enable_ci_runner ? aws_codeconnections_connection.github[0].arn : ""
}
