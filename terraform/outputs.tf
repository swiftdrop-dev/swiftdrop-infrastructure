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
  value = "https://${local.app_host}"
}

output "api_url" {
  value = "https://${local.api_host}"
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
  value = aws_cloudfront_distribution.app.id
}

output "pod_bucket" {
  value = aws_s3_bucket.pod.id
}

output "aurora_writer_endpoint" {
  value = module.aurora.cluster_endpoint
}

output "aurora_reader_endpoint" {
  value = module.aurora.cluster_reader_endpoint
}

output "aurora_master_secret_arn" {
  value = module.aurora.cluster_master_user_secret[0].secret_arn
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
  description = "Set as AWS_DEPLOY_ROLE_ARN in the backend and frontend repositories."
  value       = aws_iam_role.ci_deploy.arn
}

output "infra_plan_role_arn" {
  description = "Set as AWS_PLAN_ROLE_ARN in this repository."
  value       = aws_iam_role.infra_plan.arn
}

output "prometheus_workspace_endpoint" {
  value = aws_prometheus_workspace.main.prometheus_endpoint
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
  value = yamlencode({
    aws-load-balancer-controller = {
      clusterName = module.eks.cluster_name
      region      = local.region
      vpcId       = module.vpc.vpc_id
    }
    external-dns = {
      domainFilters = [var.hosted_zone_name]
      txtOwnerId    = module.eks.cluster_name
      env           = [{ name = "AWS_DEFAULT_REGION", value = local.region }]
    }
    cluster-autoscaler = {
      autoDiscovery = { clusterName = module.eks.cluster_name }
      awsRegion     = local.region
    }
  })
}

# Written to helm/swiftdrop/values-generated.yaml by scripts/render-values.sh.
output "helm_swiftdrop_values" {
  value = yamlencode({
    global = {
      registry = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com/${var.project}"
      region   = local.region
      appHost  = local.app_host
      apiHost  = local.api_host
      vpcCidr  = var.vpc_cidr
      # ALB subnets: the only sources allowed to reach api-gateway from outside the namespace.
      publicSubnetCidrs = module.vpc.public_subnets_cidr_blocks
      ingress = {
        certificateArn   = aws_acm_certificate_validation.api.certificate_arn
        wafAclArn        = aws_wafv2_web_acl.alb.arn
        loadBalancerName = var.alb_name
        accessLogsBucket = aws_s3_bucket.logs.id
      }
      database = {
        host             = module.aurora.cluster_endpoint
        readerHost       = module.aurora.cluster_reader_endpoint
        port             = 5432
        masterSecretName = module.aurora.cluster_master_user_secret[0].secret_arn
      }
      rabbitmq = {
        host          = local.mq_host
        port          = 5671
        managementUrl = aws_mq_broker.rabbitmq.instances[0].console_url
      }
      cache = {
        host = aws_elasticache_replication_group.cache.primary_endpoint_address
        port = 6379
      }
      podBucket = aws_s3_bucket.pod.id
    }
  })
}

output "alb_name" {
  description = "Name of the ALB the Load Balancer Controller creates for the swiftdrop Ingress"
  value       = var.alb_name
}
