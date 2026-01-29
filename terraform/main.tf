# --------------------------------------------------------------------------------
# AWS Advanced Infrastructure (LB + ECS + Database Tier + Frontend)
# --------------------------------------------------------------------------------
# ================================================================================
# INFRASTRUCTURE SUMMARY
# ================================================================================
# Region: ap-southeast-1 (Singapore)
# Strategy: Spot-First, High Availability (Capacity Rebalance enabled)
#
# Compute & Networking Strategy:
# 1. Compute (EC2/ARM64):
#    - Strategy: Use `t4g.nano` Spot Instances for all tiers (LB, API, DB).
#    - AMI: Use Generic AMI (Amazon Linux 2023) instead of ECS-Optimized AMI.
#      * Rationale: Generic AMI only requires 8GB disk space (ECS-Optimized requires 30GB+).
#    - Rationale: ARM instances are ~20% cheaper than x86 equivalents.
#
# 2. Networking (IPv6 First):
#    - Rationale: Public IPv4 addresses incur monthly costs. IPv6 is free.
#    - Implementation: 
#      * Dual-stack VPC, but heavily rely on IPv6 for URLs and APIs.
#      * Outbound: Private subnets use Egress Only Internet Gateway (EIGW).
#        (Allows pulling images/updates via IPv6, blocks inbound traffic).
#
# 3. ECS Strategy (t4g.nano):
#    - Cluster: "dev-alpha-be-cluster"
#    - Cloud Map Namespace: "dev-alpha.internal" (Private DNS in VPC)
#    - Goal: Maximize cost efficiency using `t4g.nano` (ARM64) Spot Instances.
#    - Constraint: `t4g.nano` lacks ENI Trunking support (limited ENI capacity).
#    - Solution:
#      * Essential Services (LB, DB): Use `awsvpc` mode + `distinctInstance` placement.
#        - Dedicated ENI per task = Dedicated IP (public/private).
#        - `distinctInstance` enforces strict 1-task-per-host placement:
#          * DB: Essential for exclusive access to the host-initialized persistent EBS volume mount.
#          * LB: Essential because `t4g.nano` supports only 1 attachment ENI (max 1 `awsvpc` task per host).
#      * Standard Services (API): Use `bridge` mode.
#        - Share instance ENI.
#        - Use Service Connect / Internal LB for routing.
#
# Tier 1: Public (Load Balancer Layer)
# - Service: ECS Service `lb` running HAProxy container
#   * Listens on port 80/443 (HTTP/HTTPS) from Cloudflare IPs only (IPv4/IPv6).
#   * Stats page available on port 8404 used for local health check.
#   * Service Discovery: `lb` alias (A Record).
#   * Config: Fetches Backend Config from S3 on startup.
#   * DNS Mechanism: Dynamic Cloudflare AAAA record updates via EventBridge + Lambda.
#     - Problem: ECS tasks in `awsvpc` mode on Spot Instances receive dynamic public IPv6 addresses that change on every deployment/restart.
#     - Solution: Automated DNS sync pipeline:
#       1. ECS Task State Change Event (RUNNING) triggers EventBridge Rule.
#       2. Lambda function receives event, extracts the new Public IPv6 address.
#       3. Lambda updates the Cloudflare DNS record for "api-${local.name_prefix}..." to point to the new IP.
#     - Logging: CloudWatch Logs (/aws/lambda/dev-alpha-cloudflare-updater) with 7-day retention.
#   * Logging: CloudWatch Logs (/ecs/lb) with 7-day retention.
#   * Architecture:
#     - HAProxy Config: Managed via S3
#       * Files: All configuration files
#       * Source: S3 bucket (dev-alpha-haproxy-config-{account-id})
#       * Fetched by Container Entrypoint on startup
#   * Routing:
#     - Public Traffic (Port 80):   Load-balancing for external requests
#     - Internal Traffic (Port 8080): Load-balancing for internal service-to-service calls
#     - Statistics (Port 8404):     HAProxy stats dashboard
#   * Benefits:
#     - Avoids "Service Connect tax" (sidecar overhead) by being the centralized internal LB that other services connect to,
#       handling the task of resolving SRV DNS records for internal service-to-service calls.
#     - Improves packing/cost by running Public LB tasks on the shared private instance fleet instead of dedicated public EC2 instances.
#
# Tier 2: Private (API Layer)
# - Note: Services in private subnets can run in `bridge` networking mode combined with 
#   ECS Service Connect or an Internal Load Balancer. This strategy works around the 
#   Elastic Network Interface (ENI) attachment limits of small instances and avoids 
#   complex SRV record DNS resolution issues often encountered in container networks.
#
# Tier 3: Private (Database Layer)
# - Service: ECS Service `db` running PostgreSQL 17-alpine container
#   * Port: 5432 (TCP) - Accessible from API Only.
#   * Service Discovery: `db` alias (A Record).
#   * Logging: CloudWatch Logs (/ecs/db) with 7-day retention.
#   * Storage: Persistent EBS Volume (gp3, 8GB) in ap-southeast-1a bound at `/var/lib/postgresql/data`.
#   * Config: Secrets (User, Pass, DB Name) injected from SSM Parameter Store.
#   * Self-Healing:
#     - Auto-replaces unhealthy tasks.
#     - Auto-replaces terminated instances via ASG.
#     - User Data force-attaches EBS volume on boot via API Takeover.
#
# Tier 4: Storage, Secrets & Artifacts
# - S3 Buckets:
#   * Frontend Assets: dev-alpha-fe-newsie-assets-{account-id} (versioning enabled)
#   * HAProxy Config:  dev-alpha-haproxy-config-{account-id} (versioning enabled)
#                      Stores public backend configurations for HAProxy
# - SSM Parameter Store: Secrets stored as individual SecureString parameters
#   * Database: /dev-alpha/db/root/{username,password,db-name}
#   * Cloudflare: /dev-alpha/cloudflare/{api-token,zone-id}
# - ECR Repository: Fixed name for container images (Scan on Push enabled).
# - EBS Volumes: Persistent storage for PostgreSQL data (separate from root).
#
# State Management:
# - Backend: S3 (dev-alpha-tf-state-144991380315)
# - Locking: Disabled (DynamoDB skipped)
#
# Security:
# - LB SG: Allows all ingress from API SG, All ingress from DB SG, HTTP/HTTPS from Cloudflare (IPv4/IPv6), all egress
# - API SG: Allows all ingress from LB SG, all ingress from DB SG, all egress
# - DB SG:  Allows All ingress from API SG, All ingress from LB SG, all egress
#   * Database is accessible from application containers (API) and Load Balancer (LB)
#
# Storage:
# - EBS: gp3 volumes (8GB for LB, API, and DB data) - encrypted at no extra cost
#
# Cloudflare Integration:
# - DNS: Managed via Terraform (Static) + Lambda (Dynamic ECS AAAA Records)
# - WAF/Protection: S3 bucket restricted to Cloudflare IPs only
# - Workers: Path rewriting for API (e.g. /login -> /newsie/login)
#
# Naming Scheme:
# - All resources prefixed with "${local.name_prefix}" (e.g., "dev-alpha-vpc").
# - Global tags (Project, Environment, ManagedBy) applied via provider default_tags.
# ================================================================================

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
  backend "s3" {
    bucket = "dev-alpha-tf-state-144991380315"
    key    = "terraform.tfstate"
    region = "ap-southeast-1"
  }
}

provider "aws" {
  region = local.region

  # Apply these tags to ALL resources automatically
  default_tags {
    tags = {
      Project     = local.project
      Environment = local.environment
      ManagedBy   = "Terraform"
    }
  }
}

# Enable ENI Trunking at Account Level to increase the number of awsvpc tasks per 
# EC2 instance. But since we use t4g.nano instance primarily which is not supported
# by ENI Trunking, effectively mean that each EC2 instance will only able to run 
# at most 1 awsvpc task per EC2 instance, this setting is unnecessary. But I will
# keep it here for future proof.
resource "aws_ecs_account_setting_default" "trunking" {
  name  = "awsvpcTrunking"
  value = "enabled"
}

locals {
  project     = "alpha"
  environment = "dev"
  region      = "ap-southeast-1"
  
  # Standard naming prefix: "dev-alpha"
  name_prefix = "${local.environment}-${local.project}"
  
  application_domain = "api-${local.name_prefix}.alphabkteam.ovh"
  
  # AWS Account ID for globally unique resource names
  account_id = data.aws_caller_identity.current.account_id
  
  # ECS Cluster Name
  cluster_name = "${local.name_prefix}-be-cluster"

  # User Data for LB
  lb_user_data = <<-EOT
#!/bin/bash
exec > >(tee /var/log/user-data.log|logger -t user-data -s 2>/dev/console) 2>&1
echo ">>> STARTING LB INSTANCE CONFIGURATION <<<"

# Configuration
REGION="${local.region}"
CLUSTER_NAME="${local.cluster_name}"

# Configure systemd-resolved FIRST (before Docker installation)
echo "Configuring systemd-resolved..."
mkdir -p /etc/systemd/resolved.conf.d
aws s3 sync s3://${aws_s3_bucket.system_config_bucket.id}/systemd_resolved /etc/systemd/resolved.conf.d
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
systemctl restart systemd-resolved
resolvectl flush-caches

# Install Dependencies
echo "Installing dependencies..."
dnf update -y
dnf install -y ecs-init ecs-service-connect-agent docker iptables-services iproute-tc

# Setup agent ssm worker for ecs-agent so that it work with awsvpc networking mode
# as well as service connect by allow ecs-agent to handle eni attachment handling
# messages from ecs
SSM_VER=$(amazon-ssm-agent --version | cut -d ' ' -f 4)
echo "Setting up for SSM Agent Version: $SSM_VER"
mkdir -p /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
mkdir -p /var/lib/ecs/deps/execute-command/certs
mkdir -p /var/lib/ecs/deps/execute-command/config
cp /etc/pki/tls/certs/ca-bundle.crt /var/lib/ecs/deps/execute-command/certs/tls-ca-bundle.pem
cp /usr/bin/amazon-ssm-agent /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
cp /usr/bin/ssm-agent-worker /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
cp /usr/bin/ssm-session-worker /var/lib/ecs/deps/execute-command/bin/$SSM_VER/

# Configure Docker for IPv6
echo "Configuring Docker daemon for IPv6..."
mkdir -p /etc/docker
# Enable IPv6 support in Docker, and config docker to
# setup forwarding rule to allow containers to forward
# the traffic from containers to the host. This is required
# for containers running bridge networking mode in ipv6 only
# subnets to access the internet. BUT, unlike ipv4, docker 
# does not setup masquerading forward rule on the host 
# for ipv6, since ipv6 is designed to be ubiquitous without
# needing masquerading, so we need to setup it manually
#
# Visualize:
# When a container sends IPv6 traffic:
# container → docker0 → host → eth0 → internet
# Linux will drop it by default unless you allow forwarding.
# Docker with ipv6 enabled inserts rules like:
# ip6tables -A FORWARD -i docker0 -o eth0 -j ACCEPT
# ip6tables -A FORWARD -i eth0 -o docker0 -m state --state RELATED,ESTABLISHED -j ACCEPT
# 
# We need to add our own masquerading rule to allow containers
# to use the host public ipv6 address to access the internet.
# ip6tables -t nat -A POSTROUTING -s fd00::/80 -o eth0 -j MASQUERADE
# >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
cat > /etc/docker/daemon.json <<DOCKER_CONFIG
{
  "ipv6": true,
  "fixed-cidr-v6": "fd00::/80",
  "ip6tables": true,
  "experimental": true
}
DOCKER_CONFIG
ip6tables -t nat -A POSTROUTING -s fd00::/80 -o eth0 -j MASQUERADE
sudo service ip6tables save
# Enable the Service: This ensures the rules restore on boot.
systemctl enable --now ip6tables
systemctl enable --now docker

# Configure AWS CLI for dual-stack (IPv4 + IPv6) needs because we use ipv6 only 
# subnets, and allow ecs agent to access ipv6 for it to its thing
export AWS_USE_DUALSTACK_ENDPOINT=true

# Configure ECS Agent
echo "Configuring ECS Agent..."
echo ECS_CLUSTER="$CLUSTER_NAME" >> /etc/ecs/ecs.config
echo ECS_ENABLE_SPOT_INSTANCE_DRAINING=true >> /etc/ecs/ecs.config
echo ECS_INSTANCE_IP_COMPATIBILITY=ipv6 >> /etc/ecs/ecs.config
echo ECS_ENABLE_CONTAINER_METADATA=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_ENI=true >> /etc/ecs/ecs.config
echo ECS_UPDATES_ENABLED=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_HIGH_DENSITY_ENI=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_IAM_ROLE=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_IAM_ROLE_NETWORK_HOST=true >> /etc/ecs/ecs.config

# Start Services
systemctl enable --now --no-block ecs.service

echo ">>> LB INSTANCE CONFIGURATION COMPLETE <<<"
  EOT

  # User Data for API
  api_user_data = <<-EOT
#!/bin/bash
exec > >(tee /var/log/user-data.log|logger -t user-data -s 2>/dev/console) 2>&1
echo ">>> STARTING API INSTANCE CONFIGURATION <<<"

CLUSTER_NAME="${local.cluster_name}"

# Configure systemd-resolved FIRST (before Docker installation)
echo "Configuring systemd-resolved..."
mkdir -p /etc/systemd/resolved.conf.d
aws s3 sync s3://${aws_s3_bucket.system_config_bucket.id}/systemd_resolved /etc/systemd/resolved.conf.d
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
systemctl restart systemd-resolved
resolvectl flush-caches

dnf update -y
dnf install -y ecs-init ecs-service-connect-agent docker iptables-services iproute-tc

# Setup agent ssm worker for ecs-agent so that it work with awsvpc networking mode
# as well as service connect by allow ecs-agent to handle eni attachment handling
# messages from ecs
SSM_VER=$(amazon-ssm-agent --version | cut -d ' ' -f 4)
echo "Setting up for SSM Agent Version: $SSM_VER"
mkdir -p /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
mkdir -p /var/lib/ecs/deps/execute-command/certs
mkdir -p /var/lib/ecs/deps/execute-command/config
cp /etc/pki/tls/certs/ca-bundle.crt /var/lib/ecs/deps/execute-command/certs/tls-ca-bundle.pem
cp /usr/bin/amazon-ssm-agent /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
cp /usr/bin/ssm-agent-worker /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
cp /usr/bin/ssm-session-worker /var/lib/ecs/deps/execute-command/bin/$SSM_VER/

# Configure Docker for IPv6
echo "Configuring Docker daemon for IPv6..."
mkdir -p /etc/docker
# Enable IPv6 support in Docker, and config docker to
# setup forwarding rule to allow containers to forward
# the traffic from containers to the host. This is required
# for containers running bridge networking mode in ipv6 only
# subnets to access the internet. BUT, unlike ipv4, docker 
# does not setup masquerading forward rule on the host 
# for ipv6, since ipv6 is designed to be ubiquitous without
# needing masquerading, so we need to setup it manually
#
# Visualize:
# When a container sends IPv6 traffic:
# container → docker0 → host → eth0 → internet
# Linux will drop it by default unless you allow forwarding.
# Docker with ipv6 enabled inserts rules like:
# ip6tables -A FORWARD -i docker0 -o eth0 -j ACCEPT
# ip6tables -A FORWARD -i eth0 -o docker0 -m state --state RELATED,ESTABLISHED -j ACCEPT
# 
# We need to add our own masquerading rule to allow containers
# to use the host public ipv6 address to access the internet.
# ip6tables -t nat -A POSTROUTING -s fd00::/80 -o eth0 -j MASQUERADE
# >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
cat > /etc/docker/daemon.json <<DOCKER_CONFIG
{
  "ipv6": true,
  "fixed-cidr-v6": "fd00::/80",
  "ip6tables": true,
  "experimental": true
}
DOCKER_CONFIG
ip6tables -t nat -A POSTROUTING -s fd00::/80 -o eth0 -j MASQUERADE
sudo service ip6tables save
# Enable the Service: This ensures the rules restore on boot.
systemctl enable --now ip6tables
systemctl enable --now docker

# Configure AWS CLI for dual-stack (IPv4 + IPv6) needs because we use ipv6 only 
# subnets, and allow ecs agent to access ipv6 for it to its thing
export AWS_USE_DUALSTACK_ENDPOINT=true

# Configure ECS Agent
echo "Configuring ECS Agent..."
echo ECS_CLUSTER="$CLUSTER_NAME" >> /etc/ecs/ecs.config
echo ECS_ENABLE_SPOT_INSTANCE_DRAINING=true >> /etc/ecs/ecs.config
echo ECS_INSTANCE_IP_COMPATIBILITY=ipv6 >> /etc/ecs/ecs.config
echo ECS_ENABLE_CONTAINER_METADATA=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_ENI=true >> /etc/ecs/ecs.config
echo ECS_UPDATES_ENABLED=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_HIGH_DENSITY_ENI=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_IAM_ROLE=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_IAM_ROLE_NETWORK_HOST=true >> /etc/ecs/ecs.config

systemctl enable --now --no-block ecs.service

echo ">>> API INSTANCE CONFIGURATION COMPLETE <<<"
  EOT

  db_user_data = <<-EOT
#!/bin/bash
exec > >(tee /var/log/user-data.log|logger -t user-data -s 2>/dev/console) 2>&1
echo ">>> STARTING DB INSTANCE CONFIGURATION <<<"

# Configuration
REGION="${local.region}"
VOLUME_ID="${aws_ebs_volume.db_data.id}"
MOUNT_POINT="/mnt/data"
CLUSTER_NAME="${local.cluster_name}"

# Configure systemd-resolved FIRST (before Docker installation)
echo "Configuring systemd-resolved..."
mkdir -p /etc/systemd/resolved.conf.d
aws s3 sync s3://${aws_s3_bucket.system_config_bucket.id}/systemd_resolved /etc/systemd/resolved.conf.d
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
systemctl restart systemd-resolved
resolvectl flush-caches

# 1. Install Dependencies (ECS Agent, Docker, AWS CLI)
echo "Installing dependencies..."
dnf update -y
dnf install -y ecs-init ecs-service-connect-agent docker iptables-services iproute-tc

# Setup agent ssm worker for ecs-agent so that it work with awsvpc networking mode
# as well as service connect by allow ecs-agent to handle eni attachment handling
# messages from ecs
SSM_VER=$(amazon-ssm-agent --version | cut -d ' ' -f 4)
echo "Setting up for SSM Agent Version: $SSM_VER"
mkdir -p /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
mkdir -p /var/lib/ecs/deps/execute-command/certs
mkdir -p /var/lib/ecs/deps/execute-command/config
cp /etc/pki/tls/certs/ca-bundle.crt /var/lib/ecs/deps/execute-command/certs/tls-ca-bundle.pem
cp /usr/bin/amazon-ssm-agent /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
cp /usr/bin/ssm-agent-worker /var/lib/ecs/deps/execute-command/bin/$SSM_VER/
cp /usr/bin/ssm-session-worker /var/lib/ecs/deps/execute-command/bin/$SSM_VER/

# Configure Docker for IPv6
echo "Configuring Docker daemon for IPv6..."
mkdir -p /etc/docker
# Enable IPv6 support in Docker, and config docker to
# setup forwarding rule to allow containers to forward
# the traffic from containers to the host. This is required
# for containers running bridge networking mode in ipv6 only
# subnets to access the internet. BUT, unlike ipv4, docker 
# does not setup masquerading forward rule on the host 
# for ipv6, since ipv6 is designed to be ubiquitous without
# needing masquerading, so we need to setup it manually
#
# Visualize:
# When a container sends IPv6 traffic:
# container → docker0 → host → eth0 → internet
# Linux will drop it by default unless you allow forwarding.
# Docker with ipv6 enabled inserts rules like:
# ip6tables -A FORWARD -i docker0 -o eth0 -j ACCEPT
# ip6tables -A FORWARD -i eth0 -o docker0 -m state --state RELATED,ESTABLISHED -j ACCEPT
# 
# We need to add our own masquerading rule to allow containers
# to use the host public ipv6 address to access the internet.
# ip6tables -t nat -A POSTROUTING -s fd00::/80 -o eth0 -j MASQUERADE
# >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
cat > /etc/docker/daemon.json <<DOCKER_CONFIG
{
  "ipv6": true,
  "fixed-cidr-v6": "fd00::/80",
  "ip6tables": true,
  "experimental": true
}
DOCKER_CONFIG
ip6tables -t nat -A POSTROUTING -s fd00::/80 -o eth0 -j MASQUERADE
sudo service ip6tables save
# Enable the Service: This ensures the rules restore on boot.
systemctl enable --now ip6tables
systemctl enable --now docker

# Configure AWS CLI for dual-stack (IPv4 + IPv6) needs because we use ipv6 only 
# subnets, and allow ecs agent to access ipv6 for it to its thing
export AWS_USE_DUALSTACK_ENDPOINT=true

# Configure ECS Agent
echo "Configuring ECS Agent..."
echo ECS_CLUSTER="$CLUSTER_NAME" >> /etc/ecs/ecs.config
echo ECS_ENABLE_SPOT_INSTANCE_DRAINING=true >> /etc/ecs/ecs.config
echo ECS_INSTANCE_IP_COMPATIBILITY=ipv6 >> /etc/ecs/ecs.config
echo ECS_ENABLE_CONTAINER_METADATA=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_ENI=true >> /etc/ecs/ecs.config
echo ECS_UPDATES_ENABLED=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_HIGH_DENSITY_ENI=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_IAM_ROLE=true >> /etc/ecs/ecs.config
echo ECS_ENABLE_TASK_IAM_ROLE_NETWORK_HOST=true >> /etc/ecs/ecs.config

# 3. Wait for Volume Availability (Non-Aggressive)
echo "Waiting for volume to become available..."

TOKEN=$(curl -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
INSTANCE_ID=$(curl -H "X-aws-ec2-metadata-token: $TOKEN" -s http://169.254.169.254/latest/meta-data/instance-id)

# Wait for volume to become available (no force detach)
echo "Checking volume state..."
aws ec2 wait volume-available --volume-ids $VOLUME_ID --region $REGION

echo "Attaching volume to self..."
aws ec2 attach-volume --volume-id $VOLUME_ID --instance-id $INSTANCE_ID --device /dev/sdf --region $REGION

# Wait for attachment
echo "Waiting for volume to attach..."
aws ec2 wait volume-in-use --volume-ids $VOLUME_ID --region $REGION

# 4. Mount Volume
echo "Mounting volume..."
mkdir -p $MOUNT_POINT

# Check if formatted
if ! blkid /dev/sdf; then
  echo "Volume not formatted. Formatting as XFS..."
  mkfs.xfs /dev/sdf
fi

mount /dev/sdf $MOUNT_POINT
echo "/dev/sdf $MOUNT_POINT xfs defaults,nofail 0 2" >> /etc/fstab

# Ensure permissions for Postgres container (UID 999 is standard for official postgres image)
echo "Setting permissions for mount point..."
chown -R 999:999 $MOUNT_POINT
chmod 700 $MOUNT_POINT

# 5. Start ECS Agent
systemctl enable --now --no-block ecs.service

echo ">>> DB INSTANCE CONFIGURATION COMPLETE <<<"
  EOT
}

# --------------------------------------------------------------------------------
# Data Sources
# --------------------------------------------------------------------------------

data "aws_availability_zones" "available" { state = "available" }

data "aws_caller_identity" "current" {}

data "aws_ami" "amazon_linux_2023_x86" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
}

data "aws_ami" "amazon_linux_2023_arm" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-arm64"]
  }
}

data "aws_ami" "amazon_linux_2023_ecs_arm" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-ecs-hvm-2023.*-arm64"]
  }
}

# --------------------------------------------------------------------------------
# 1. Networking
# --------------------------------------------------------------------------------

resource "aws_vpc" "main_vpc" {
  cidr_block                       = "10.0.0.0/16"
  assign_generated_ipv6_cidr_block = true
  enable_dns_hostnames             = true
  enable_dns_support               = true
  tags = { Name = "${local.name_prefix}-vpc" }
}

resource "aws_internet_gateway" "gw" {
  vpc_id = aws_vpc.main_vpc.id
  tags = { Name = "${local.name_prefix}-igw" }
}

resource "aws_egress_only_internet_gateway" "eigw" {
  vpc_id = aws_vpc.main_vpc.id
  tags = { Name = "${local.name_prefix}-eigw" }
}

resource "aws_subnet" "public_subnets" {
  count                            = 3
  vpc_id                           = aws_vpc.main_vpc.id
  cidr_block                       = cidrsubnet(aws_vpc.main_vpc.cidr_block, 8, count.index + 1)
  ipv6_cidr_block                  = cidrsubnet(aws_vpc.main_vpc.ipv6_cidr_block, 8, count.index + 1)
  availability_zone                = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch          = false
  assign_ipv6_address_on_creation  = true
  tags = { Name = "${local.name_prefix}-public-subnet-${count.index + 1}" }
}

resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.main_vpc.id
  route {
    ipv6_cidr_block = "::/0"
    gateway_id      = aws_internet_gateway.gw.id
  }
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.gw.id
  }
  tags = { Name = "${local.name_prefix}-public-rt" }
}

resource "aws_route_table_association" "public_assoc" {
  count          = 3
  subnet_id      = aws_subnet.public_subnets[count.index].id
  route_table_id = aws_route_table.public_rt.id
}

resource "aws_subnet" "private_subnets" {
  count                           = 3
  vpc_id                          = aws_vpc.main_vpc.id
  cidr_block                      = cidrsubnet(aws_vpc.main_vpc.cidr_block, 8, count.index + 10)
  ipv6_cidr_block                 = cidrsubnet(aws_vpc.main_vpc.ipv6_cidr_block, 8, count.index + 10)
  availability_zone               = data.aws_availability_zones.available.names[count.index]
  assign_ipv6_address_on_creation = true
  tags = { Name = "${local.name_prefix}-private-subnet-${count.index + 1}" }
}

resource "aws_route_table" "private_rt" {
  count  = 3
  vpc_id = aws_vpc.main_vpc.id
  
  route {
    ipv6_cidr_block        = "::/0"
    egress_only_gateway_id = aws_egress_only_internet_gateway.eigw.id
  }
  
  tags = { Name = "${local.name_prefix}-private-rt-${count.index + 1}" }
}

resource "aws_route_table_association" "private_assoc" {
  count          = 3
  subnet_id      = aws_subnet.private_subnets[count.index].id
  route_table_id = aws_route_table.private_rt[count.index].id
}

# S3 VPC Gateway Endpoint (Free - enables private S3 access without IPv4)
resource "aws_vpc_endpoint" "s3" {
  vpc_id          = aws_vpc.main_vpc.id
  service_name    = "com.amazonaws.${local.region}.s3"
  route_table_ids = concat(
    [aws_route_table.public_rt.id],
    aws_route_table.private_rt[*].id
  )
  
  tags = { Name = "${local.name_prefix}-s3-endpoint" }
}

# --------------------------------------------------------------------------------
# 2. Security Groups
# --------------------------------------------------------------------------------

resource "aws_security_group" "lb_sg" {
  name        = "${local.name_prefix}-lb-sg"
  description = "Security group for LB instances"
  vpc_id      = aws_vpc.main_vpc.id

  # Allow all egress traffic
  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
    description      = "Allow all outbound"
  }
  tags = { Name = "${local.name_prefix}-lb-sg" }
}

resource "aws_security_group" "api_sg" {
  name        = "${local.name_prefix}-api-ecs-sg"
  description = "Security group for API ECS instances"
  vpc_id      = aws_vpc.main_vpc.id

  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
    description      = "Allow all outbound"
  }
  tags = { Name = "${local.name_prefix}-ecs-sg" }
}

resource "aws_security_group" "db_sg" {
  name        = "${local.name_prefix}-db-sg"
  description = "Security group for Database"
  vpc_id      = aws_vpc.main_vpc.id

  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
    description      = "Allow all outbound"
  }

  tags = { Name = "${local.name_prefix}-db-sg" }
}

# EC2 Instance Connect Endpoint Security Group
resource "aws_security_group" "eic_endpoint_sg" {
  name        = "${local.name_prefix}-eic-endpoint-sg"
  description = "Security group for EC2 Instance Connect Endpoint"
  vpc_id      = aws_vpc.main_vpc.id

  egress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
    description = "Allow SSH to instances"
  }

  tags = { Name = "${local.name_prefix}-eic-endpoint-sg" }
}

resource "aws_ec2_instance_connect_endpoint" "main" {
  subnet_id           = aws_subnet.private_subnets[0].id
  security_group_ids  = [aws_security_group.eic_endpoint_sg.id]
  preserve_client_ip  = false  # Required for dual-stack (IPv4+IPv6) subnets
  
  tags = { Name = "${local.name_prefix}-eic-endpoint" }
}

# Public ingress rules for LB instance (from cloudflare + HTTP only)
resource "aws_security_group_rule" "lb_ingress_http" {
  type              = "ingress"
  from_port         = 80
  to_port           = 80
  protocol          = "tcp"
  security_group_id = aws_security_group.lb_sg.id
  cidr_blocks       = data.cloudflare_ip_ranges.cloudflare.ipv4_cidr_blocks
  ipv6_cidr_blocks  = data.cloudflare_ip_ranges.cloudflare.ipv6_cidr_blocks
  description       = "Allow HTTP from Cloudflare"
}

# SSH from EC2 Instance Connect Endpoint
resource "aws_security_group_rule" "lb_ingress_ssh_from_eic" {
  type                     = "ingress"
  from_port                = 22
  to_port                  = 22
  protocol                 = "tcp"
  security_group_id        = aws_security_group.lb_sg.id
  source_security_group_id = aws_security_group.eic_endpoint_sg.id
  description              = "Allow SSH from EIC Endpoint"
}

# SSH from EC2 Instance Connect Endpoint for DB
resource "aws_security_group_rule" "db_ingress_ssh_from_eic" {
  type                     = "ingress"
  from_port                = 22
  to_port                  = 22
  protocol                 = "tcp"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = aws_security_group.eic_endpoint_sg.id
  description              = "Allow SSH from EIC Endpoint"
}

# SSH from EC2 Instance Connect Endpoint for API ECS
resource "aws_security_group_rule" "api_ingress_ssh_from_eic" {
  type                     = "ingress"
  from_port                = 22
  to_port                  = 22
  protocol                 = "tcp"
  security_group_id        = aws_security_group.api_sg.id
  source_security_group_id = aws_security_group.eic_endpoint_sg.id
  description              = "Allow SSH from EIC Endpoint"
}

resource "aws_security_group_rule" "api_ingress_from_lb" {
  type                     = "ingress"
  from_port                = 0
  to_port                  = 0
  protocol                 = "-1"
  security_group_id        = aws_security_group.api_sg.id
  source_security_group_id = aws_security_group.lb_sg.id
  description              = "Allow traffic from LB"
}

resource "aws_security_group_rule" "lb_ingress_from_api" {
  type                     = "ingress"
  from_port                = 0
  to_port                  = 0
  protocol                 = "-1"
  security_group_id        = aws_security_group.lb_sg.id
  source_security_group_id = aws_security_group.api_sg.id
  description              = "Allow traffic from API"
}

resource "aws_security_group_rule" "lb_ingress_from_db" {
  type                     = "ingress"
  from_port                = 0
  to_port                  = 0
  protocol                 = "-1"
  security_group_id        = aws_security_group.lb_sg.id
  source_security_group_id = aws_security_group.db_sg.id
  description              = "Allow traffic from DB"
}

resource "aws_security_group_rule" "db_ingress_from_api" {
  type                     = "ingress"
  from_port                = 0
  to_port                  = 0
  protocol                 = "-1"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = aws_security_group.api_sg.id
  description              = "Allow traffic from API"
}

resource "aws_security_group_rule" "db_ingress_from_lb" {
  type                     = "ingress"
  from_port                = 0
  to_port                  = 0
  protocol                 = "-1"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = aws_security_group.lb_sg.id
  description              = "Allow traffic from LB"
}

resource "aws_security_group_rule" "api_ingress_from_db" {
  type                     = "ingress"
  from_port                = 0
  to_port                  = 0
  protocol                 = "-1"
  security_group_id        = aws_security_group.api_sg.id
  source_security_group_id = aws_security_group.db_sg.id
  description              = "Allow traffic from DB"
}

resource "aws_security_group_rule" "lb_ingress_self" {
  type              = "ingress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  security_group_id = aws_security_group.lb_sg.id
  self              = true
  description       = "Allow traffic from same security group"
}

resource "aws_security_group_rule" "api_ingress_self" {
  type              = "ingress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  security_group_id = aws_security_group.api_sg.id
  self              = true
  description       = "Allow traffic from same security group"
}

resource "aws_security_group_rule" "db_ingress_self" {
  type              = "ingress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  security_group_id = aws_security_group.db_sg.id
  self              = true
  description       = "Allow traffic from same security group"
}

# --------------------------------------------------------------------------------
# 3. ECS Cluster & Capacity Provider
# --------------------------------------------------------------------------------
#
# --------------------------------------------------------------------------------
# ARCHITECTURE NOTE: ECS SCALING & PROTECTION MECHANISMS
# --------------------------------------------------------------------------------
# This setup relies on 3 distinct ECS features working in unison.
#
# 1. MANAGED SCALING
#    - Problem:   Manual calculation of needed instances is error-prone and slow.
#    - Solution:  Automatically calculates N instances needed for M tasks.
#    - Component: Capacity Provider Reservation Metric (CloudWatch).
#    - Mechanism: ECS creates an Automatic Scaling Policy attached to the ASG.
#                 This Policy reads the CloudWatch Alarms (High/Low) and adjusts `DesiredCapacity`.
#                 Formula: (Required / Active) * 100. Target = 100.
#    - Failure Mode: "Silent Failure" can occur if the ASG Scaling Policy is linked to an old/deleted
#                    ECS Cluster ID (orphaned). Alarms fire, but the Policy ignores them.
#                    Fix: Refresh/Recreate the Capacity Provider Association.
#                    Debug: View ECS Cluster "Infrastructure" -> "Capacity Providers" (Must be ACTIVE).
#                           View ASG "Automatic Scaling" tab -> Check for "Target Tracking Policy".
#                           Or CLI: `aws ecs describe-clusters --clusters <name> --include ATTACHMENTS`
#                           Look for `status="FAILED"` or `details` with "ResourceNotFoundException".
#    - Visibility: CloudWatch Alarms (High/Low) & ASG Scaling Policies tab.
#
# 2. MANAGED PROTECTION & DRAINING
#    - Problem:   ASG kills instances strictly by age/zone. If it kills an instance with tasks:
#                 1. Tasks die abruptly.
#                 2. ECS Scheduler sees task failure and PENDING tasks.
#                 3. ECS Scale-Out triggers to place these tasks on a NEW instance.
#                 Result: "Oscillation" (Scale In -> Kill -> Scale Out) with no net scale down.
#                 NOTE: Even with Managed Draining, without Protection, tasks may not be rescheduled
#                 to remaining instances in time before termination, preventing true graceful scaling.
#    - Solution:  Prevents ASG from terminating instances until ECS has safely drained them.
#    - Component: AmazonECSManaged Tag + ECS Control Plane + IAM + Lifecycle Hook.
#    - Mechanism: 
#                 [MANAGED PROTECTION] ECS proactively calls `SetInstanceProtection=true` on busy instances
#                                      to BLOCK termination. (Uses Role `AWSServiceRoleForECS`).
#                                      It calls `SetInstanceProtection=false` when NO tasks are running.
#                                      CRITICAL: IAM Condition `Null: { AmazonECSManaged: false }` REQUIRES tag presence.
#                 [MANAGED DRAINING]   When ASG terminates an instance (e.g. empty or unprotected):
#                                      1. Hook triggers `Terminating:Wait`.
#                              2. EventBridge signals ECS -> ECS safely drains tasks.
#                              3. ECS calls `CompleteLifecycleAction` to finish termination.
#    - Visibility: CloudTrail (`SetInstanceProtection`), ASG Activity (Hook), EventBridge Metrics.
# --------------------------------------------------------------------------------

resource "aws_ecs_cluster" "main_cluster" {
  name = local.cluster_name
  tags = { Name = local.cluster_name }
}

resource "aws_ecs_capacity_provider" "api_ecs_cp" {
  name = "${local.name_prefix}-api-ecs-cp"

  auto_scaling_group_provider {
    auto_scaling_group_arn = aws_autoscaling_group.api_ecs_asg.arn
    managed_scaling {
      maximum_scaling_step_size = 1000
      minimum_scaling_step_size = 1
      status                    = "ENABLED"
      target_capacity           = 100
    }
    managed_termination_protection = "ENABLED"
  }
}

resource "aws_ecs_capacity_provider" "lb_ecs_cp" {
  name = "${local.name_prefix}-lb-ecs-cp"

  auto_scaling_group_provider {
    auto_scaling_group_arn = aws_autoscaling_group.lb_ecs_asg.arn
    managed_scaling {
      maximum_scaling_step_size = 1000
      minimum_scaling_step_size = 1
      status                    = "ENABLED"
      target_capacity           = 100
    }
    managed_termination_protection = "ENABLED"
  }
}

resource "aws_ecs_capacity_provider" "db_ecs_cp" {
  name = "${local.name_prefix}-db-ecs-cp"

  auto_scaling_group_provider {
    auto_scaling_group_arn = aws_autoscaling_group.db_ecs_asg.arn
    managed_scaling {
      maximum_scaling_step_size = 1000
      minimum_scaling_step_size = 1
      status                    = "ENABLED"
      target_capacity           = 100
    }
    managed_termination_protection = "ENABLED"
  }
}

resource "aws_ecs_cluster_capacity_providers" "main" {
  cluster_name       = aws_ecs_cluster.main_cluster.name
  capacity_providers = [
    aws_ecs_capacity_provider.api_ecs_cp.name,
    aws_ecs_capacity_provider.lb_ecs_cp.name,
    aws_ecs_capacity_provider.db_ecs_cp.name
  ]
  default_capacity_provider_strategy {
    base              = 1
    weight            = 100
    capacity_provider = aws_ecs_capacity_provider.api_ecs_cp.name
  }
}

# --------------------------------------------------------------------------------
# 4. IAM Roles
# --------------------------------------------------------------------------------

# LB Role
resource "aws_iam_role" "lb_ecs_node_role" {
  name = "${local.name_prefix}-lb-ecs-node-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_policy" "lb_task_s3_policy" {
  name = "${local.name_prefix}-lb-task-s3-policy"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          "${aws_s3_bucket.haproxy_config_bucket.arn}",
          "${aws_s3_bucket.haproxy_config_bucket.arn}/*"
        ]
      }
    ]
  })
}

resource "aws_iam_role" "lb_task_role" {
  name = "${local.name_prefix}-lb-task-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lb_task_attach" {
  role       = aws_iam_role.lb_task_role.name
  policy_arn = aws_iam_policy.lb_task_s3_policy.arn
}

resource "aws_iam_role_policy_attachment" "lb_ecs_node_ssm_attach" {
  role       = aws_iam_role.lb_ecs_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "lb_ecs_node_attach" {
  role       = aws_iam_role.lb_ecs_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_instance_profile" "lb_ecs_node_profile" {
  name = "${local.name_prefix}-lb-ecs-node-profile"
  role = aws_iam_role.lb_ecs_node_role.name
}

# API ECS Node Role
resource "aws_iam_role" "api_ecs_node_role" {
  name = "${local.name_prefix}-api-ecs-node-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "api_ecs_node_attach" {
  role       = aws_iam_role.api_ecs_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_role_policy_attachment" "api_ecs_node_ssm_attach" {
  role       = aws_iam_role.api_ecs_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "api_ecs_node_profile" {
  name = "${local.name_prefix}-api-ecs-node-profile"
  role = aws_iam_role.api_ecs_node_role.name
}

# DB ECS Node Role
resource "aws_iam_role" "db_ecs_node_role" {
  name = "${local.name_prefix}-db-ecs-node-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_policy" "db_ecs_node_volume_policy" {
  name = "${local.name_prefix}-db-ecs-node-policy"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ec2:AttachVolume",
          "ec2:DetachVolume",
          "ec2:DescribeVolumes",
          "ec2:DescribeInstances"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "db_ecs_node_volume_attach" {
  role       = aws_iam_role.db_ecs_node_role.name
  policy_arn = aws_iam_policy.db_ecs_node_volume_policy.arn
}

resource "aws_iam_role_policy_attachment" "db_ecs_node_ssm_attach" {
  role       = aws_iam_role.db_ecs_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "db_ecs_node_attach" {
  role       = aws_iam_role.db_ecs_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_instance_profile" "db_ecs_node_profile" {
  name = "${local.name_prefix}-db-ecs-node-profile"
  role = aws_iam_role.db_ecs_node_role.name
}

resource "aws_iam_role" "db_task_role" {
  name = "${local.name_prefix}-db-task-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "db_task_ssm_attach" {
  role       = aws_iam_role.db_task_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Common ECS Task Execution Role
resource "aws_iam_role" "ecs_task_execution_role" {
  name = "${local.name_prefix}-ecs-task-execution-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_task_execution_attach" {
  role       = aws_iam_role.ecs_task_execution_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_policy" "ecs_task_execution_secrets_policy" {
  name = "${local.name_prefix}-ecs-task-execution-secrets-policy"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ssm:GetParameter",
          "ssm:GetParameters"
        ]
        Resource = "arn:aws:ssm:${local.region}:${local.account_id}:parameter/${local.name_prefix}/*"
      },
      {
        Effect = "Allow"
        Action = ["logs:CreateLogGroup"]
        Resource = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/ecs/*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_task_execution_secrets_attach" {
  role       = aws_iam_role.ecs_task_execution_role.name
  policy_arn = aws_iam_policy.ecs_task_execution_secrets_policy.arn
}

resource "aws_iam_policy" "node_s3_system_config_policy" {
  name = "${local.name_prefix}-node-s3-system-config-policy"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          "${aws_s3_bucket.system_config_bucket.arn}",
          "${aws_s3_bucket.system_config_bucket.arn}/*"
        ]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lb_node_system_config_attach" {
  role       = aws_iam_role.lb_ecs_node_role.name
  policy_arn = aws_iam_policy.node_s3_system_config_policy.arn
}

resource "aws_iam_role_policy_attachment" "api_node_system_config_attach" {
  role       = aws_iam_role.api_ecs_node_role.name
  policy_arn = aws_iam_policy.node_s3_system_config_policy.arn
}

resource "aws_iam_role_policy_attachment" "db_node_system_config_attach" {
  role       = aws_iam_role.db_ecs_node_role.name
  policy_arn = aws_iam_policy.node_s3_system_config_policy.arn
}

# --------------------------------------------------------------------------------
# 5. Launch Templates
# --------------------------------------------------------------------------------
resource "aws_launch_template" "lb_ecs_lt" {
  name                   = "${local.name_prefix}-lb-ecs-lt"
  update_default_version = true
  image_id      = data.aws_ami.amazon_linux_2023_arm.id

  iam_instance_profile {
    name = aws_iam_instance_profile.lb_ecs_node_profile.name
  }

  network_interfaces {
    associate_public_ip_address = false
    ipv4_address_count          = 1
    ipv6_address_count          = 1
    security_groups             = [aws_security_group.lb_sg.id]
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 8
      volume_type = "gp3"
      encrypted   = true
    }
  }

  user_data               = base64gzip(local.lb_user_data)
  
  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name_prefix}-lb-ecs-instance" }
  }
}

resource "aws_launch_template" "api_ecs_lt" {
  name                   = "${local.name_prefix}-api-ecs-lt"
  update_default_version = true
  image_id      = data.aws_ami.amazon_linux_2023_arm.id

  iam_instance_profile {
    name = aws_iam_instance_profile.api_ecs_node_profile.name
  }

  network_interfaces {
    associate_public_ip_address = false
    ipv6_address_count          = 1
    security_groups             = [aws_security_group.api_sg.id]
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 8
      volume_type = "gp3"
      encrypted   = true
    }
  }

  user_data               = base64encode(local.api_user_data)

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name_prefix}-api-ecs-instance" }
  }
}

resource "aws_launch_template" "db_ecs_lt" {
  name                   = "${local.name_prefix}-db-ecs-lt"
  update_default_version = true
  image_id               = data.aws_ami.amazon_linux_2023_arm.id

  iam_instance_profile {
    name = aws_iam_instance_profile.db_ecs_node_profile.name
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 8
      volume_type = "gp3"
      encrypted   = true
    }
  }

  network_interfaces {
    associate_public_ip_address = false
    ipv6_address_count          = 1
    security_groups             = [aws_security_group.db_sg.id]
  }

  user_data = base64encode(local.db_user_data)

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name_prefix}-db-ecs-instance" }
  }
}

# --------------------------------------------------------------------------------
# 6. Auto Scaling Groups
# --------------------------------------------------------------------------------

resource "aws_autoscaling_group" "lb_ecs_asg" {
  name                = "${local.name_prefix}-lb-ecs-asg"
  vpc_zone_identifier = aws_subnet.public_subnets[*].id
  desired_capacity    = 0
  min_size            = 0
  max_size            = 2
  capacity_rebalance  = true
  protect_from_scale_in = true

  depends_on = [aws_ecs_account_setting_default.trunking]

  mixed_instances_policy {
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.lb_ecs_lt.id
        version            = "$Latest"
      }

      override {
        instance_type = "t4g.nano"
      }
    }

    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "price-capacity-optimized"
    }
  }

  tag {
    key                 = "Name"
    value               = "${local.name_prefix}-lb-ecs-node"
    propagate_at_launch = true
  }

  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 0
      max_healthy_percentage = 100
    }
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }
}

resource "aws_autoscaling_group" "api_ecs_asg" {
  name                  = "${local.name_prefix}-api-ecs-asg"
  vpc_zone_identifier   = aws_subnet.private_subnets[*].id
  desired_capacity      = 0
  min_size              = 0
  max_size              = 3
  capacity_rebalance    = true
  protect_from_scale_in = true

  depends_on = [aws_ecs_account_setting_default.trunking]

  mixed_instances_policy {
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.api_ecs_lt.id
        version            = "$Latest"
      }

      override {
        # save cost
        # instance_type = "t3.nano"
        instance_type = "t4g.nano"
      }
    }

    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "price-capacity-optimized"
    }
  }

  tag {
    key                 = "Name"
    value               = "${local.name_prefix}-api-ecs-node"
    propagate_at_launch = true
  }

  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 0
      max_healthy_percentage = 100
    }
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }
}

resource "aws_autoscaling_group" "db_ecs_asg" {
  name                = "${local.name_prefix}-db-ecs-asg"
  # Restrict to the AZ where the EBS volume exists
  vpc_zone_identifier = [aws_subnet.private_subnets[0].id] 
  desired_capacity    = 1
  min_size            = 1
  max_size            = 2
  protect_from_scale_in = true

  depends_on = [aws_ecs_account_setting_default.trunking]
  
  # Use Spot Instances
  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "price-capacity-optimized"
    }
    
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.db_ecs_lt.id
        version            = "$Latest"
      }
      override {
        instance_type = "t4g.nano" # ARM instance for DB
      }
    }
  }

  tag {
    key                 = "Name"
    value               = "${local.name_prefix}-db-ecs-node"
    propagate_at_launch = true
  }

  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 0
      max_healthy_percentage = 100
    }
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }
}

# --------------------------------------------------------------------------------
# 7. Storage & Artifacts
# --------------------------------------------------------------------------------

# HAProxy Configuration Bucket
resource "aws_s3_bucket" "haproxy_config_bucket" {
  bucket        = "${local.name_prefix}-haproxy-config-${local.account_id}"
  force_destroy = true

  tags = { Name = "${local.name_prefix}-haproxy-config" }
}

resource "aws_s3_bucket_public_access_block" "haproxy_config_bucket_block" {
  bucket                  = aws_s3_bucket.haproxy_config_bucket.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_object" "haproxy_configs" {
  for_each = fileset("${path.module}/haproxy_config", "*")
  bucket   = aws_s3_bucket.haproxy_config_bucket.id
  key      = each.value
  source   = "${path.module}/haproxy_config/${each.value}"
  etag     = filemd5("${path.module}/haproxy_config/${each.value}")
}

resource "aws_s3_bucket_versioning" "haproxy_config_bucket_versioning" {
  bucket = aws_s3_bucket.haproxy_config_bucket.id
  versioning_configuration { status = "Enabled" }
}

# System Config Bucket
resource "aws_s3_bucket" "system_config_bucket" {
  bucket        = "${local.name_prefix}-system-config-${local.account_id}"
  force_destroy = true
  tags = { Name = "${local.name_prefix}-system-config" }
}

resource "aws_s3_bucket_public_access_block" "system_config_bucket_block" {
  bucket                  = aws_s3_bucket.system_config_bucket.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_object" "systemd_resolved_configs" {
  for_each = fileset("${path.module}/systemd_resolved_config", "*")
  bucket   = aws_s3_bucket.system_config_bucket.id
  key      = "systemd_resolved/${each.value}"
  source   = "${path.module}/systemd_resolved_config/${each.value}"
  etag     = filemd5("${path.module}/systemd_resolved_config/${each.value}")
}

# --------------------------------------------------------------------------------
# 8. SSM Parameter Store (Secrets)
# --------------------------------------------------------------------------------
resource "random_password" "root_db_password_val" {
  length           = 16
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_ssm_parameter" "root_db_password" {
  name        = "/${local.name_prefix}/db/root/password"
  description = "PostgreSQL root password for ${local.project} ${local.environment}"
  type        = "SecureString"
  value       = random_password.root_db_password_val.result

  lifecycle {
    ignore_changes = [value]
  }

  tags = { Name = "${local.name_prefix}-root-db-password" }
}

resource "aws_ssm_parameter" "root_db_username" {
  name        = "/${local.name_prefix}/db/root/username"
  description = "PostgreSQL root username for ${local.project} ${local.environment}"
  type        = "String"
  value       = "postgres"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-root-db-username" }
}

resource "aws_ssm_parameter" "root_db_name" {
  name        = "/${local.name_prefix}/db/root/db-name"
  description = "PostgreSQL root database name for ${local.project} ${local.environment}"
  type        = "String"
  value       = "postgres"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-root-db-name" }
}

# Cloudflare credentials
resource "aws_ssm_parameter" "cloudflare_api_token" {
  name        = "/${local.name_prefix}/cloudflare/api-token"
  description = "Cloudflare API token for ${local.project} ${local.environment}"
  type        = "SecureString"
  value       = "PLACEHOLDER"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-cloudflare-api-token" }
}

resource "aws_ssm_parameter" "cloudflare_zone_id" {
  name        = "/${local.name_prefix}/cloudflare/zone-id"
  description = "Cloudflare zone ID for ${local.project} ${local.environment}"
  type        = "String"
  value       = "PLACEHOLDER"
  
  lifecycle {
    ignore_changes = [value]
  }
  
  tags = { Name = "${local.name_prefix}-cloudflare-zone-id" }
}

# --------------------------------------------------------------------------------
# 9. Service Discovery (AWS Cloud Map)
# --------------------------------------------------------------------------------

resource "aws_service_discovery_private_dns_namespace" "main" {
  name        = "${local.name_prefix}.internal"
  description = "Service discovery namespace for ${local.project} ${local.environment}"
  vpc         = aws_vpc.main_vpc.id
}

resource "aws_service_discovery_service" "db" {
  name = "db"

  dns_config {
    namespace_id = aws_service_discovery_private_dns_namespace.main.id

    dns_records {
      ttl  = 10
      type = "A"
    }

    dns_records {
      ttl  = 10
      type = "AAAA"
    }

    routing_policy = "MULTIVALUE"
  }

  health_check_custom_config {
    failure_threshold = 1
  }
}

resource "aws_service_discovery_service" "lb" {
  name = "lb"

  dns_config {
    namespace_id = aws_service_discovery_private_dns_namespace.main.id

    dns_records {
      ttl  = 10
      type = "A"
    }

    dns_records {
      ttl  = 10
      type = "AAAA"
    }

    routing_policy = "MULTIVALUE"
  }

  health_check_custom_config {
    failure_threshold = 1
  }
}

# --------------------------------------------------------------------------------
# 11. Database (PostgreSQL on ARM)
# --------------------------------------------------------------------------------
# 11.1 Persistent Storage (EBS)
resource "aws_ebs_volume" "db_data" {
  availability_zone = aws_subnet.private_subnets[0].availability_zone
  size              = 8
  type              = "gp3"
  encrypted         = true

  tags = {
    Name = "${local.name_prefix}-db-data"
  }
}

# --------------------------------------------------------------------------------
# CloudWatch Log Groups (with Retention Policy)
# --------------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "lb_logs" {
  name              = "/ecs/lb"
  retention_in_days = 7
}

resource "aws_cloudwatch_log_group" "db_logs" {
  name              = "/ecs/db"
  retention_in_days = 7
}

resource "aws_ecs_task_definition" "db_task" {
  family                   = "db-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["EC2"]
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn
  task_role_arn            = aws_iam_role.db_task_role.arn
  cpu                      = 2048
  # t4g.nano report memory of 418 MB available
  memory                   = 414

  container_definitions = jsonencode([
    {
      name      = "db"
      image     = "postgres:17-alpine"
      cpu       = 0
      memory    = 350
      essential = true
      
      environment = [
        {
          name  = "POSTGRES_HOST_AUTH_METHOD"
          value = "scram-sha-256"
        }
      ]
      
      secrets = [
        { name = "POSTGRES_PASSWORD", valueFrom = aws_ssm_parameter.root_db_password.arn },
        { name = "POSTGRES_USER", valueFrom = aws_ssm_parameter.root_db_username.arn },
        { name = "POSTGRES_DB", valueFrom = aws_ssm_parameter.root_db_name.arn }
      ]

      portMappings = [
        {
          containerPort = 5432
          protocol      = "tcp"
          name          = "db"
        }
      ]
      
      mountPoints = [
        {
          sourceVolume  = "pgdata"
          containerPath = "/var/lib/postgresql/data"
          readOnly      = false
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = "/ecs/db"
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "db"
          "awslogs-create-group"  = "true"
        }
      }
    },
    {
      name      = "pgbouncer"
      image     = "edoburu/pgbouncer:v1.25.1-p0"
      cpu       = 0
      memory    = 32
      essential = false

      environment = [
        {
          name  = "DB_HOST"
          value = "127.0.0.1"
        },
        {
          name  = "DB_PORT"
          value = "5432"
        },
        {
          name  = "AUTH_TYPE"
          value = "scram-sha-256"
        },
        {
          name  = "POOL_MODE"
          value = "transaction" # Best for high concurrency, connections returned to pool after each transaction
        },
        {
          name  = "LISTEN_PORT"
          value = "6432"
        },
        {
          name  = "LISTEN_ADDR"
          value = "*"
        }
      ]

      secrets = [
        # Credentials for the default user.
        # PgBouncer uses these to:
        # 1. Generate the initial 'userlist.txt' for local auth.
        # 2. Create the specific database entry in pgbouncer.ini.
        { name = "DB_PASSWORD", valueFrom = aws_ssm_parameter.root_db_password.arn },
        { name = "DB_USER", valueFrom = aws_ssm_parameter.root_db_username.arn },

        # 'The Bouncer': This user LOGINs to the real Postgres DB to verify passwords for other users.
        # Must have read access to pg_shadow (root/superuser has this by default).
        # Enables "Dynamic Connection Pooling Credentials" -> users can be added in DB without restarting PgBouncer.
        # If NOT set: You must manually maintain the 'userlist.txt' with respective username and password and reload PgBouncer for every new connection requires new credential.
        { name = "AUTH_USER", valueFrom = aws_ssm_parameter.root_db_username.arn },
        
        # 'The Managers': List of users allowed to access the special 'pgbouncer' virtual admin database.
        # Can run commands like PAUSE, RELOAD, SHOW STATS.
        { name = "ADMIN_USERS", valueFrom = aws_ssm_parameter.root_db_username.arn }
      ]

      portMappings = [
        {
          containerPort = 6432
          protocol      = "tcp"
          name          = "pgbouncer"
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = "/ecs/db"
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "pgbouncer"
          "awslogs-create-group"  = "true"
        }
      }
    },
    {
      name      = "valkey"
      image     = "valkey/valkey:8-alpine"
      cpu       = 0
      memory    = 32
      essential = false

      portMappings = [
        {
          containerPort = 6379
          protocol      = "tcp"
          name          = "valkey"
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = "/ecs/db"
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "valkey"
          "awslogs-create-group"  = "true"
        }
      }
    }
  ])

  volume {
    name      = "pgdata"
    host_path = "/mnt/data"
  }
}

resource "aws_ecs_service" "db_service" {
  name            = "db"
  cluster         = aws_ecs_cluster.main_cluster.id
  task_definition = aws_ecs_task_definition.db_task.arn
  desired_count   = 1

  enable_execute_command = true

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  deployment_minimum_healthy_percent = 0 # Allow old task to stop first
  deployment_maximum_percent         = 100 # Don't allow 2 tasks simultaneously

  capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.db_ecs_cp.name
    weight            = 100
  }

  service_registries {
    registry_arn = aws_service_discovery_service.db.arn
  }

  network_configuration {
    subnets         = [aws_subnet.private_subnets[0].id]
    security_groups = [aws_security_group.db_sg.id]
  }

  # The reason we use distinctInstance is to prevent the task from being 
  # scheduled on the same EC2 instance that was about to going to be replaced
  # with another spot instance, making sure if new task spin up it will always
  # be placed on the newly EC2 spot instance instead of the old one
  placement_constraints {
    type = "distinctInstance"
  }
}

resource "aws_ecs_task_definition" "lb_task" {
  family                   = "lb-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["EC2"]
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn
  task_role_arn            = aws_iam_role.lb_task_role.arn
  cpu                      = 512
  memory                   = 103

  container_definitions = jsonencode([
    {
      name      = "lb"
      image     = "haproxy:lts-alpine"
      user      = "root"
      cpu       = 0
      memory    = 103
      essential = true
      
      entrypoint = [
        "/bin/sh",
        "-c",
        <<-EOF
          set -e
          echo ">>> STARTING LB CONTAINER (Lambda managed DNS) <<<"
          
          # 1. Install Dependencies
          apk add --no-cache aws-cli curl jq
          
          # 2. Configuration
          REGION="${local.region}"
          BUCKET="${aws_s3_bucket.haproxy_config_bucket.id}"
          
          # 3. Fetch Configs
          echo "Fetching configs from S3..."
          mkdir -p /etc/haproxy/certs /etc/haproxy/conf.d
          aws s3 sync "s3://$BUCKET" /etc/haproxy/conf.d --delete --region "$REGION"
          
          # 4. Handover to HAProxy
          echo "Starting HAProxy with: $@"
          exec "$0" "$@"
        EOF
      ]
      # Override default command to use our custom config directory synced from S3
      # Default image uses /usr/local/etc/haproxy/haproxy.cfg
      command = ["haproxy", "-W", "-db", "-f", "/etc/haproxy/conf.d"]
      
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = "/ecs/lb"
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "lb"
          "awslogs-create-group"  = "true"
        }
      }
      
      portMappings = [
        {
          containerPort = 80
          protocol      = "tcp"
          name          = "http"
        },
        {
          containerPort = 8404
          protocol      = "tcp"
        }
      ]
    }
  ])
}

resource "aws_ecs_service" "lb_service" {
  name            = "lb"
  cluster         = aws_ecs_cluster.main_cluster.id
  task_definition = aws_ecs_task_definition.lb_task.arn
  desired_count   = 1

  enable_execute_command = true

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  capacity_provider_strategy {
    # use api_ecs_cp to take pack all ecs task as closely as possible
    capacity_provider = aws_ecs_capacity_provider.api_ecs_cp.name
    weight            = 100
  }

  service_registries {
    registry_arn = aws_service_discovery_service.lb.arn
  }

  network_configuration {
    subnets         = aws_subnet.public_subnets[*].id
    security_groups = [aws_security_group.lb_sg.id]
  }

  # The reason we use distinctInstance is each lb service instance to have its own
  # routable IPv6 address to register to Cloudflare, which is why we choose awsvpc
  # over bridge,but because we primarily use t4g.nano instance which is not 
  # supported by ENI Trunking, effectively mean that each EC2 instance will only
  # able to run at most 1 awsvpc task per EC2 instance, so we use distinctInstance
  # to ensure each lb service instance has its own EC2 instance, so that it has its
  # own ENI for awsvpc to register to Cloudflare
  placement_constraints {
    type = "distinctInstance"
  }
}

# --------------------------------------------------------------------------------
# 12. Lambda Automation (Cloudflare DNS Updater)
# --------------------------------------------------------------------------------

data "archive_file" "lambda_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda/cloudflare_dns_updater/index.py"
  output_path = "${path.module}/lambda/cloudflare_dns_updater/lambda.zip"
}

resource "aws_iam_role" "lambda_exec_role" {
  name = "${local.name_prefix}-lambda-exec-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_policy" "lambda_policy" {
  name = "${local.name_prefix}-lambda-policy"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.lambda_log_group.arn}:*"
      },
      {
        Effect = "Allow"
        Action = ["ssm:GetParameter"]
        Resource = [
          aws_ssm_parameter.cloudflare_api_token.arn,
          aws_ssm_parameter.cloudflare_zone_id.arn
        ]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_attach" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = aws_iam_policy.lambda_policy.arn
}

resource "aws_lambda_function" "cloudflare_updater" {
  filename         = data.archive_file.lambda_zip.output_path
  function_name    = "${local.name_prefix}-cloudflare-updater"
  role             = aws_iam_role.lambda_exec_role.arn
  handler          = "index.handler"
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
  runtime          = "python3.11"
  timeout          = 30

  environment {
    variables = {
      CF_TOKEN_PARAM    = aws_ssm_parameter.cloudflare_api_token.name
      CF_ZONE_ID_PARAM  = aws_ssm_parameter.cloudflare_zone_id.name
      DOMAIN_NAME       = local.application_domain
    }
  }
}

resource "aws_cloudwatch_event_rule" "ecs_task_state_change" {
  name        = "${local.name_prefix}-ecs-task-state"
  description = "Capture ECS Task State Changes for LB/DB"
  event_pattern = jsonencode({
    source      = ["aws.ecs"]
    detail-type = ["ECS Task State Change"]
    detail = {
      clusterArn = [aws_ecs_cluster.main_cluster.arn]
      group      = ["service:lb"]
      lastStatus = ["RUNNING", "STOPPED"]
    }
  })
}

resource "aws_cloudwatch_event_target" "lambda_target" {
  rule      = aws_cloudwatch_event_rule.ecs_task_state_change.name
  target_id = "SendToLambda"
  arn       = aws_lambda_function.cloudflare_updater.arn
}

resource "aws_lambda_permission" "allow_cloudwatch" {
  statement_id  = "AllowExecutionFromCloudWatch"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.cloudflare_updater.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.ecs_task_state_change.arn
}

resource "aws_cloudwatch_log_group" "lambda_log_group" {
  name              = "/aws/lambda/${local.name_prefix}-cloudflare-updater"
  retention_in_days = 7
}

# --------------------------------------------------------------------------------
# 12. Outputs
# --------------------------------------------------------------------------------

output "vpc_id" { value = aws_vpc.main_vpc.id }
output "ecs_cluster_name" { value = aws_ecs_cluster.main_cluster.name }
output "lb_public_subnets" { value = aws_subnet.public_subnets[*].id }
output "lb_security_group" { value = aws_security_group.lb_sg.id }
output "api_security_group" { value = aws_security_group.api_sg.id }
output "haproxy_config_bucket_name" { value = aws_s3_bucket.haproxy_config_bucket.id }
output "ecs_task_execution_role_arn" { value = aws_iam_role.ecs_task_execution_role.arn }
