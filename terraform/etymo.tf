# --------------------------------------------------------------------------------
# Storage & Artifacts
# --------------------------------------------------------------------------------

# --------------------------------------------------------------------------------
# Container Registry
# --------------------------------------------------------------------------------
resource "aws_ecr_repository" "etymo_ecr" {
  name                 = "${local.environment}/etymo-be"
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  force_delete = true

  tags = { Name = "${local.environment}-etymo-be" }
}

# Etymo Frontend Assets Bucket
resource "aws_s3_bucket" "etymo_fe_bucket" {
  bucket        = "${local.name_prefix}-fe-etymo-assets-${local.account_id}"
  force_destroy = true 

  tags = { Name = "${local.name_prefix}-fe-etymo-assets" }
}

resource "aws_s3_bucket_public_access_block" "etymo_fe_bucket_block" {
  bucket                  = aws_s3_bucket.etymo_fe_bucket.id
  block_public_acls       = true
  block_public_policy     = false
  ignore_public_acls      = true
  restrict_public_buckets = false
}

resource "aws_s3_bucket_versioning" "etymo_fe_bucket_versioning" {
  bucket = aws_s3_bucket.etymo_fe_bucket.id
  versioning_configuration { status = "Enabled" }
}

# --------------------------------------------------------------------------------
# Frontend Hosting (S3 + Cloudflare Cache)
# --------------------------------------------------------------------------------
resource "aws_s3_bucket_website_configuration" "etymo_fe_website" {
  bucket = aws_s3_bucket.etymo_fe_bucket.id

  index_document {
    suffix = "index.html"
  }

  error_document {
    key = "index.html"
  }
}

resource "aws_s3_bucket_policy" "etymo_fe_policy" {
  bucket = aws_s3_bucket.etymo_fe_bucket.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowCloudflareOnly"
        Effect    = "Allow"
        Principal = "*"
        Action    = "s3:GetObject"
        Resource  = "${aws_s3_bucket.etymo_fe_bucket.arn}/*"
        Condition = {
          IpAddress = {
            "aws:SourceIp" = data.cloudflare_ip_ranges.cloudflare.ipv4_cidr_blocks
          }
        }
      },
      {
        Sid       = "AllowCloudflareIPv6"
        Effect    = "Allow"
        Principal = "*"
        Action    = "s3:GetObject"
        Resource  = "${aws_s3_bucket.etymo_fe_bucket.arn}/*"
        Condition = {
          IpAddress = {
            "aws:SourceIp" = data.cloudflare_ip_ranges.cloudflare.ipv6_cidr_blocks
          }
        }
      }
    ]
  })
  depends_on = [aws_s3_bucket_public_access_block.etymo_fe_bucket_block]
}

# --------------------------------------------------------------------------------
# DNS Records
# --------------------------------------------------------------------------------

# Frontend: etymo-dev-alpha.alphabkteam.ovh -> S3 Website
resource "cloudflare_record" "etymo_fe_cf_record" {
  zone_id = var.cloudflare_zone_id
  name    = "etymo-${local.name_prefix}.alphabkteam.ovh"
  content = aws_s3_bucket_website_configuration.etymo_fe_website.website_endpoint
  type    = "CNAME"
  proxied = true
}

# API: etymo-dev-alpha.alphabkteam.ovh/api/* -> api-dev-alpha.alphabkteam.ovh/etymo/* -> etymo ECS service (registered automatically when ecs service startup)
resource "cloudflare_workers_route" "etymo_router_route" {
  zone_id     = var.cloudflare_zone_id
  pattern     = "etymo-${local.name_prefix}.alphabkteam.ovh/*"
  script_name = cloudflare_workers_script.etymo_router.name
}

resource "cloudflare_workers_script" "etymo_router" {
  account_id = var.cloudflare_account_id
  name       = "etymo-router"
  content    = templatefile("${path.module}/worker-script/etymo.js", {
    s3_endpoint = aws_s3_bucket_website_configuration.etymo_fe_website.website_endpoint
  })
  module     = true
}

# IAM Role
resource "aws_iam_role" "etymo_github_actions_role" {
  name = "${local.name_prefix}-etymo-github-actions-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRoleWithWebIdentity"
        Effect = "Allow"
        Principal = {
          Federated = aws_iam_openid_connect_provider.github.arn
        }
        Condition = {
          StringLike = {
            "token.actions.githubusercontent.com:sub" = [
              "repo:alpha-bkteam/*",
            ]
          }
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          }
        }
      }
    ]
  })
}

# IAM Policy
resource "aws_iam_policy" "etymo_github_actions_policy" {
  name        = "${local.name_prefix}-etymo-github-actions-policy"
  description = "Permissions for GitHub Actions to build and deploy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # ECR Permissions
      {
        Sid    = "ECRAuth"
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken"
        ]
        Resource = "*"
      },
      {
        Sid    = "ECRPushPull"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage"
        ]
        Resource = "*" # Consider scoping to specific repo if created via Terraform later
      },
      # ECS Permissions
      {
        Sid    = "ECSDeploy"
        Effect = "Allow"
        Action = [
          "ecs:DescribeTaskDefinition",
          "ecs:RegisterTaskDefinition",
          "ecs:DeregisterTaskDefinition",
          "ecs:DescribeServices",
          "ecs:UpdateService"
        ]
        Resource = "*"
      },
      # PassRole (Required to pass Task Execution Role and Task Role to ECS)
      {
        Sid    = "PassRole"
        Effect = "Allow"
        Action = "iam:PassRole"
        Resource = [
          aws_iam_role.ecs_task_execution_role.arn,
          aws_iam_role.api_ecs_node_role.arn,
          aws_iam_role.etymo_task_role.arn
        ]
      },
      # S3 Permissions (for Frontend Deploy)
      {
        Sid    = "S3Deploy"
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:DeleteObject",
          "s3:ListBucket",
          "s3:GetBucketLocation"
        ]
        Resource = [
          "arn:aws:s3:::dev-alpha-fe-etymo-assets-144991380315",
          "arn:aws:s3:::dev-alpha-fe-etymo-assets-144991380315/*"
        ]
      }
    ]
  })
}

# Attach Policy
resource "aws_iam_role_policy_attachment" "etymo_github_actions_attach" {
  role       = aws_iam_role.etymo_github_actions_role.name
  policy_arn = aws_iam_policy.etymo_github_actions_policy.arn
}

output "etymo_github_actions_role_arn" {
  value = aws_iam_role.etymo_github_actions_role.arn
  description = "Role ARN to use in GitHub Actions"
}
output "etymo_fe_bucket_website_endpoint" {
  value = aws_s3_bucket_website_configuration.etymo_fe_website.website_endpoint
}
output "etymo_fe_bucket_name" { value = aws_s3_bucket.etymo_fe_bucket.id }

# --------------------------------------------------------------------------------
# Etymo Backend ECS Service
# --------------------------------------------------------------------------------

# CloudWatch Log Group
resource "aws_cloudwatch_log_group" "etymo_logs" {
  name              = "/ecs/etymo"
  retention_in_days = 7
}

# Service Discovery (SRV Record for Bridge Mode)
resource "aws_service_discovery_service" "etymo" {
  name = "_etymo._tcp"

  dns_config {
    namespace_id = aws_service_discovery_private_dns_namespace.main.id

    dns_records {
      ttl  = 10
      type = "SRV"
    }

    routing_policy = "MULTIVALUE"
  }

  health_check_custom_config {
    failure_threshold = 1
  }
}

# Database credentials
resource "aws_ssm_parameter" "etymo_db_username" {
  name        = "/${local.name_prefix}/db/etymo/username"
  description = "Database username for ${local.project} ${local.environment} for etymo service"
  type        = "SecureString"
  value       = "PLACEHOLDER"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-etymo-db-username" }
}

resource "aws_ssm_parameter" "etymo_db_password" {
  name        = "/${local.name_prefix}/db/etymo/password"
  description = "Database password for ${local.project} ${local.environment} for etymo service"
  type        = "SecureString"
  value       = "PLACEHOLDER"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-etymo-db-password" }
}

resource "aws_ssm_parameter" "etymo_db_name" {
  name        = "/${local.name_prefix}/db/etymo/db-name"
  description = "PostgreSQL etymo database name for ${local.project} ${local.environment}"
  type        = "String"
  value       = "postgres"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-etymo-db-name" }
}

resource "aws_ssm_parameter" "etymo_db_url" {
  name        = "/${local.name_prefix}/db/etymo/url"
  description = "Database URL for ${local.project} ${local.environment} for etymo service"
  type        = "SecureString"
  value       = "PLACEHOLDER"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-etymo-db-url" }
}

# IAM Task Role for Etymo
resource "aws_iam_role" "etymo_task_role" {
  name = "${local.name_prefix}-etymo-task-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

# ECS Task Definition
resource "aws_ecs_task_definition" "etymo_task" {
  family                   = "etymo-task"
  network_mode             = "bridge"
  requires_compatibilities = ["EC2"]
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn
  task_role_arn            = aws_iam_role.etymo_task_role.arn
  cpu                      = 512
  memory                   = 103

  container_definitions = jsonencode([
    {
      name      = "etymo"
      image     = "${replace(replace(aws_ecr_repository.etymo_ecr.repository_url, ".amazonaws.com", ".on.aws"), ".dkr.ecr.", ".dkr-ecr.")}:latest"
      cpu       = 0
      memory    = 103
      essential = true

      command = ["-Djava.net.preferIPv6Addresses=true"]

      environment = [
        {
          name  = "APP_REDIS_ENABLED"
          value = "true"
        },
        {
          name  = "QUARKUS_REDIS_HOSTS"
          value = "redis://db.${local.name_prefix}.internal:6379"
        }
      ]

      secrets = [
        { name = "QUARKUS_DATASOURCE_USERNAME", valueFrom = aws_ssm_parameter.etymo_db_username.arn },
        { name = "QUARKUS_DATASOURCE_PASSWORD", valueFrom = aws_ssm_parameter.etymo_db_password.arn },
        { name = "QUARKUS_DATASOURCE_DB_NAME", valueFrom = aws_ssm_parameter.etymo_db_name.arn },
        { name = "QUARKUS_DATASOURCE_JDBC_URL", valueFrom = aws_ssm_parameter.etymo_db_url.arn }
      ]

      # Use host's systemd-resolved Stub Listener for split-horizon DNS routing.
      # 172.17.0.1 is the Docker bridge gateway where DNSStubListenerExtra is configured.
      # This enables NAT64 routing (discord.com -> NAT64 DNS) while keeping internal
      # services (*.internal -> VPC DNS) working. awsvpc tasks don't use this setting
      # and rely on VPC DNS (10.0.0.2) directly.
      dnsServers = ["172.17.0.1"]

      portMappings = [
        {
          containerPort = 8080
          hostPort      = 0  # Dynamic port mapping for bridge mode
          protocol      = "tcp"
          name          = "etymo"
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = "/ecs/etymo"
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "etymo"
          "awslogs-create-group"  = "true"
        }
      }
    }
  ])
}

# ECS Service
resource "aws_ecs_service" "etymo_service" {
  name            = "etymo"
  cluster         = aws_ecs_cluster.main_cluster.id
  task_definition = aws_ecs_task_definition.etymo_task.arn
  desired_count   = 1

  enable_execute_command = true

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.api_ecs_cp.name
    weight            = 100
  }

  ordered_placement_strategy {
    type  = "binpack"
    field = "memory"
  }

  service_registries {
    registry_arn   = aws_service_discovery_service.etymo.arn
    container_name = "etymo"
    container_port = 8080
  }
}
