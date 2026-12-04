# One EKS cluster over the three private app subnets. Access is through EKS access entries, workload
# AWS credentials through EKS Pod Identity (pod-identity.tf).

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = local.name
  kubernetes_version = var.kubernetes_version

  vpc_id                   = module.vpc.vpc_id
  subnet_ids               = module.vpc.private_subnets
  control_plane_subnet_ids = module.vpc.private_subnets

  # Private endpoint for nodes; public endpoint only for the admin CIDRs so kubectl works from a laptop.
  endpoint_private_access      = true
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.admin_cidrs

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true

  # Envelope-encrypt Kubernetes Secrets with the platform key.
  create_kms_key = false
  encryption_config = {
    provider_key_arn = aws_kms_key.main.arn
    resources        = ["secrets"]
  }

  enabled_log_types                      = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  cloudwatch_log_group_retention_in_days = var.log_retention_days
  cloudwatch_log_group_kms_key_id        = aws_kms_key.main.arn

  addons = {
    vpc-cni = {
      before_compute = true
      most_recent    = true
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
        env = {
          # More pod IPs per node without exhausting the /20 subnets.
          ENABLE_PREFIX_DELEGATION = "true"
          WARM_PREFIX_TARGET       = "1"
        }
      })
    }
    eks-pod-identity-agent = {
      before_compute = true
      most_recent    = true
    }
    coredns = {
      most_recent = true
    }
    kube-proxy = {
      most_recent = true
    }
    aws-ebs-csi-driver = {
      most_recent = true
      pod_identity_association = [{
        role_arn        = module.ebs_csi_pod_identity.iam_role_arn
        service_account = "ebs-csi-controller-sa"
      }]
    }
    amazon-cloudwatch-observability = {
      most_recent = true
      pod_identity_association = [{
        role_arn        = module.cloudwatch_observability_pod_identity.iam_role_arn
        service_account = "cloudwatch-agent"
      }]
      # Defaults enable enhanced Container Insights, Fluent Bit container logs and Application
      # Signals; workloads opt in to Java auto-instrumentation with a pod annotation (Helm values).
    }
  }

  eks_managed_node_groups = merge(
    # Cluster add-ons and controllers. Tainted so application pods stay on the apps group.
    var.dedicated_system_nodes ? {
      system = {
        ami_type       = "AL2023_x86_64_STANDARD"
        instance_types = [var.system_node_instance_type]
        min_size       = var.system_node_scaling.min
        desired_size   = var.system_node_scaling.desired
        max_size       = var.system_node_scaling.max

        labels = { "swiftdrop.io/workload" = "system" }
        taints = {
          critical-addons = {
            key    = "CriticalAddonsOnly"
            value  = "true"
            effect = "NO_SCHEDULE"
          }
        }

        block_device_mappings = local.node_root_volume
        metadata_options      = local.node_metadata_options
        iam_role_additional_policies = {
          ssm = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
        }
      }
    } : {},
    {
      # api-gateway and the services.
      apps = {
        ami_type       = "AL2023_x86_64_STANDARD"
        instance_types = length(var.apps_node_instance_types) > 0 ? var.apps_node_instance_types : [var.apps_node_instance_type]
        capacity_type  = var.node_capacity_type
        min_size       = var.apps_node_scaling.min
        desired_size   = var.apps_node_scaling.desired
        max_size       = var.apps_node_scaling.max

        # Without a dedicated system group this group also carries the add-ons (label "system", untainted).
        labels = { "swiftdrop.io/workload" = var.dedicated_system_nodes ? "apps" : "system" }

        update_config = {
          max_unavailable = 1
        }

        block_device_mappings = local.node_root_volume
        metadata_options      = local.node_metadata_options
        iam_role_additional_policies = {
          ssm = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
        }
      }
    },
  )

  # Node-to-node traffic (pod east-west) is allowed by the module's node security group rules. The
  # node security group keeps the module's kubernetes.io/cluster/<name> tag: the Load Balancer
  # Controller adds its ALB -> pod rules to the one security group carrying it.

  access_entries = merge(
    {
      for arn in var.cluster_admin_arns : "admin-${md5(arn)}" => {
        principal_arn = arn
        policy_associations = {
          admin = {
            policy_arn   = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    },
    {
      # CI deploys only into the application namespace. The AWS-managed AmazonEKSEditPolicy has a fixed
      # rule set without CRDs, so helm could not manage the chart's ExternalSecrets. Instead the role
      # joins a Kubernetes group that the platform chart binds to the in-cluster `edit` ClusterRole in
      # the swiftdrop namespace only (helm/platform/templates/ci-rbac.yaml). `edit` aggregates the
      # External Secrets CRDs and cannot create Roles or RoleBindings.
      ci = {
        principal_arn     = aws_iam_role.ci_deploy.arn
        kubernetes_groups = [local.ci_deployers_group]
      }
    },
  )
}

locals {
  node_root_volume = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 50
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  # IMDSv2 only, and a hop limit of 1 so pods cannot borrow the node role: they use Pod Identity.
  node_metadata_options = {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
}
