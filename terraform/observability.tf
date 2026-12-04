# Logs:    Fluent Bit (CloudWatch Observability add-on) -> /aws/containerinsights/<cluster>/application
# Metrics: Container Insights (enhanced) -> CloudWatch; AMP managed scraper -> Amazon Managed Prometheus
# Traces:  Application Signals (OpenTelemetry Java agent injected by the add-on) -> X-Ray
# Alarms:  SNS topic -> email

# ---------------------------------------------------------------------------------------------------
# Log groups the add-on writes to, created up front so retention and encryption apply from the start.
# ---------------------------------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "container_insights" {
  for_each = toset(["application", "dataplane", "host", "performance"])

  name              = "/aws/containerinsights/${local.name}/${each.value}"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn
}

# ---------------------------------------------------------------------------------------------------
# Amazon Managed Service for Prometheus with an agentless managed scraper (AWS default scrape config:
# API server, kubelet, cAdvisor, CoreDNS). The scraper's RBAC is in helm/platform.
# ---------------------------------------------------------------------------------------------------

resource "aws_prometheus_workspace" "main" {
  count = var.enable_managed_prometheus ? 1 : 0

  alias       = local.name
  kms_key_arn = aws_kms_key.main.arn

  logging_configuration {
    log_group_arn = "${aws_cloudwatch_log_group.prometheus[0].arn}:*"
  }
}

resource "aws_cloudwatch_log_group" "prometheus" {
  count = var.enable_managed_prometheus ? 1 : 0

  name              = "/aws/prometheus/${local.name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn
}

data "aws_prometheus_default_scraper_configuration" "this" {
  count = var.enable_managed_prometheus ? 1 : 0
}

resource "aws_prometheus_scraper" "eks" {
  count = var.enable_managed_prometheus ? 1 : 0

  alias                = local.name
  scrape_configuration = data.aws_prometheus_default_scraper_configuration.this[0].configuration

  source {
    eks {
      cluster_arn        = module.eks.cluster_arn
      subnet_ids         = module.vpc.private_subnets
      security_group_ids = [module.eks.node_security_group_id]
    }
  }

  destination {
    amp {
      workspace_arn = aws_prometheus_workspace.main[0].arn
    }
  }
}

# With API authentication the service creates the scraper's EKS access entry itself, mapped to the
# Kubernetes user aps-collector-user; its RBAC is in helm/platform/templates/aps-collector-rbac.yaml.

# ---------------------------------------------------------------------------------------------------
# Amazon Managed Grafana (optional: requires IAM Identity Center in the account).
# ---------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "grafana_assume" {
  count = var.enable_managed_grafana ? 1 : 0

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["grafana.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "grafana" {
  count = var.enable_managed_grafana ? 1 : 0

  name               = "${local.name}-grafana"
  assume_role_policy = data.aws_iam_policy_document.grafana_assume[0].json
}

resource "aws_iam_role_policy_attachment" "grafana" {
  for_each = var.enable_managed_grafana ? toset([
    "arn:${local.partition}:iam::aws:policy/AmazonPrometheusQueryAccess",
    "arn:${local.partition}:iam::aws:policy/service-role/AmazonGrafanaCloudWatchAccess",
    "arn:${local.partition}:iam::aws:policy/AWSXrayReadOnlyAccess",
  ]) : toset([])

  role       = aws_iam_role.grafana[0].name
  policy_arn = each.value
}

resource "aws_grafana_workspace" "main" {
  count = var.enable_managed_grafana ? 1 : 0

  name                     = local.name
  account_access_type      = "CURRENT_ACCOUNT"
  authentication_providers = ["AWS_SSO"]
  permission_type          = "SERVICE_MANAGED"
  role_arn                 = aws_iam_role.grafana[0].arn
  data_sources             = ["PROMETHEUS", "CLOUDWATCH", "XRAY"]
}

# ---------------------------------------------------------------------------------------------------
# Alarms
# ---------------------------------------------------------------------------------------------------

resource "aws_sns_topic" "alarms" {
  name              = "${local.name}-alarms"
  kms_master_key_id = aws_kms_key.main.arn
}

resource "aws_sns_topic_subscription" "alarms_email" {
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

locals {
  alarm_actions = [aws_sns_topic.alarms.arn]
}

# Any message in a dead-letter queue is a failed event or webhook.
resource "aws_cloudwatch_metric_alarm" "dlq_depth" {
  for_each = toset(local.dead_letter_queues)

  alarm_name          = "${local.name}-dlq-${each.value}"
  alarm_description   = "Messages are waiting in ${each.value}: an event or webhook failed after its retries."
  namespace           = "AWS/AmazonMQ"
  metric_name         = "MessageCount"
  dimensions          = { Broker = aws_mq_broker.rabbitmq.broker_name, VirtualHost = "/", Queue = each.value }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# Work piling up in the broker for 10 minutes.
resource "aws_cloudwatch_metric_alarm" "mq_backlog" {
  alarm_name          = "${local.name}-mq-backlog"
  alarm_description   = "More than 1000 messages queued on the broker for 10 minutes."
  namespace           = "AWS/AmazonMQ"
  metric_name         = "MessageCount"
  dimensions          = { Broker = aws_mq_broker.rabbitmq.broker_name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 1000
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "mq_memory" {
  alarm_name          = "${local.name}-mq-memory"
  alarm_description   = "RabbitMQ memory use is above 80% of its high watermark: publishers will soon be blocked."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = 80
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "usage"
    expression  = "100 * used / limit"
    label       = "Memory used (%)"
    return_data = true
  }
  metric_query {
    id = "used"
    metric {
      namespace   = "AWS/AmazonMQ"
      metric_name = "RabbitMQMemUsed"
      dimensions  = { Broker = aws_mq_broker.rabbitmq.broker_name }
      period      = 300
      stat        = "Maximum"
    }
  }
  metric_query {
    id = "limit"
    metric {
      namespace   = "AWS/AmazonMQ"
      metric_name = "RabbitMQMemLimit"
      dimensions  = { Broker = aws_mq_broker.rabbitmq.broker_name }
      period      = 300
      stat        = "Minimum"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "aurora_cpu" {
  alarm_name        = "${local.name}-aurora-cpu"
  alarm_description = "Aurora CPU above 80% for 10 minutes."
  namespace         = "AWS/RDS"
  metric_name       = "CPUUtilization"
  dimensions = (var.database_mode == "aurora" ? { DBClusterIdentifier = module.aurora[0].cluster_id }
  : { DBInstanceIdentifier = aws_db_instance.postgres[0].identifier })
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "aurora_freeable_memory" {
  for_each = (var.database_mode == "aurora" ? { for k, v in module.aurora[0].cluster_instances : k => v.identifier }
  : { one = aws_db_instance.postgres[0].identifier })

  alarm_name         = "${local.name}-aurora-memory-${each.key}"
  alarm_description  = "Database instance ${each.value} is low on freeable memory."
  namespace          = "AWS/RDS"
  metric_name        = "FreeableMemory"
  dimensions         = { DBInstanceIdentifier = each.value }
  statistic          = "Minimum"
  period             = 300
  evaluation_periods = 2
  # 1 GiB on Aurora; 100 MiB on the 1 GiB Free plan instance.
  threshold           = var.database_mode == "aurora" ? 1073741824 : 104857600
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "aurora_replica_lag" {
  # Only meaningful with a reader (high_availability).
  count = var.high_availability && var.database_mode == "aurora" ? 1 : 0

  alarm_name          = "${local.name}-aurora-replica-lag"
  alarm_description   = "Aurora reader is more than 1 second behind the writer."
  namespace           = "AWS/RDS"
  metric_name         = "AuroraReplicaLagMaximum"
  dimensions          = { DBClusterIdentifier = module.aurora[0].cluster_id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  threshold           = 1000
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# Pods crash-looping or killed for memory in the application namespace (Container Insights).
resource "aws_cloudwatch_metric_alarm" "pod_failures" {
  for_each = {
    crashloop = "pod_container_status_waiting_reason_crash_loop_back_off"
    oomkilled = "pod_container_status_terminated_reason_oom_killed"
  }

  alarm_name          = "${local.name}-pods-${each.key}"
  alarm_description   = "Containers in namespace ${local.namespace} are ${each.key == "crashloop" ? "in CrashLoopBackOff" : "being OOMKilled"}."
  namespace           = "ContainerInsights"
  metric_name         = each.value
  dimensions          = { ClusterName = module.eks.cluster_name, Namespace = local.namespace }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# The ALB exists once the Load Balancer Controller has reconciled the Ingress: enable after the first
# helm install with enable_alb_alarms = true.
data "aws_lb" "app" {
  count = var.enable_alb_alarms ? 1 : 0
  name  = var.alb_name
}

resource "aws_cloudwatch_metric_alarm" "alb_5xx_rate" {
  count = var.enable_alb_alarms ? 1 : 0

  alarm_name          = "${local.name}-alb-5xx-rate"
  alarm_description   = "More than 1% of ALB requests returned 5xx for 5 minutes."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 5
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "rate"
    expression  = "100 * (FILL(elb5xx, 0) + FILL(target5xx, 0)) / requests"
    label       = "5xx (%)"
    return_data = true
  }
  metric_query {
    id = "requests"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "RequestCount"
      dimensions  = { LoadBalancer = data.aws_lb.app[0].arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
  metric_query {
    id = "elb5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_ELB_5XX_Count"
      dimensions  = { LoadBalancer = data.aws_lb.app[0].arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
  metric_query {
    id = "target5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      dimensions  = { LoadBalancer = data.aws_lb.app[0].arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "alb_latency_p95" {
  count = var.enable_alb_alarms ? 1 : 0

  alarm_name          = "${local.name}-alb-latency-p95"
  alarm_description   = "ALB p95 target response time above 1.5 s for 5 minutes."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  dimensions          = { LoadBalancer = data.aws_lb.app[0].arn_suffix }
  extended_statistic  = "p95"
  period              = 60
  evaluation_periods  = 5
  threshold           = 1.5
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# ---------------------------------------------------------------------------------------------------
# Spend guard
# ---------------------------------------------------------------------------------------------------

resource "aws_budgets_budget" "monthly" {
  name         = "${local.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Track usage before credits. With the default (credits subtracted) an account living on credits
  # always shows $0 and the alerts never fire, even as the credit balance runs out.
  cost_types {
    include_credit = false
    include_refund = false
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alarm_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alarm_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alarm_email]
  }
}
