# Helm values for the swiftdrop chart that depend on this environment. Exposed as an output for
# scripts/render-values.sh and as an SSM parameter (ci.tf) for the backend deploy pipeline.
locals {
  helm_swiftdrop_values = yamlencode(merge({
    global = {
      registry = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com/${var.project}"
      region   = local.region
      appHost  = local.app_host
      apiHost  = local.api_host
      vpcCidr  = var.vpc_cidr
      # ALB subnets: the only sources allowed to reach api-gateway from outside the namespace.
      publicSubnetCidrs = module.vpc.public_subnets_cidr_blocks
      ingress = {
        certificateArn   = var.use_custom_domain ? aws_acm_certificate_validation.api[0].certificate_arn : ""
        scheme           = var.use_custom_domain ? "internet-facing" : "internal"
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
  }, local.helm_swiftdrop_sizing))

  # Lean profile: one replica per service except api-gateway and parcel-service, which keep two (their
  # PodDisruptionBudgets keep them answering while a pod is replaced): 12 JVMs instead of 20, sized
  # to fit two 2-vCPU/8-GiB nodes. CPU requests are small, so the HPAs target 200% of the request
  # (300m) and stop at 3 replicas. The memory limit stays 1Gi: the JVM takes 75% of it as heap
  # (javaToolOptions) and the Application Signals Java agent needs headroom beyond that.
  # (jsondecode lets the two branches have different shapes.)
  helm_swiftdrop_sizing = jsondecode(var.high_availability ? "{}" : jsonencode({
    serviceDefaults = {
      replicas = 1
      resources = {
        requests = { cpu = "150m", memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
      autoscaling = { maxReplicas = 3, targetCPUUtilization = 200 }
    }
    services = {
      dispatch-service = { autoscaling = { minReplicas = 1 } }
      tracking-service = { autoscaling = { minReplicas = 1 } }
    }
  }))
}
