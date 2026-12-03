# Helm values for the swiftdrop chart that depend on this environment. Exposed as an output for
# scripts/render-values.sh and as an SSM parameter (ci.tf) for the backend deploy pipeline.
locals {
  helm_swiftdrop_values = yamlencode({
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
