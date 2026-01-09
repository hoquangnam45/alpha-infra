# --------------------------------------------------------------------------------
# CircleCI OIDC Provider & IAM Role
# --------------------------------------------------------------------------------

# 1. OIDC Provider for CircleCI
resource "aws_iam_openid_connect_provider" "circleci" {
  url             = "https://oidc.circleci.com/org/${var.circleci_org_id}"
  client_id_list  = ["${var.circleci_org_id}"]
  thumbprint_list = ["9e99a48a9960b14926bb7f3b02e22da2b0ab7280"] # CircleCI Root CA Thumbprint
}

# 2. IAM Role for CircleCI
resource "aws_iam_role" "circleci_deploy_role" {
  name = "${local.name_prefix}-circleci-deploy-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Federated = aws_iam_openid_connect_provider.circleci.arn
        }
        Action = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringLike = {
            "oidc.circleci.com/org/${var.circleci_org_id}:sub" : "org/${var.circleci_org_id}/*"
          }
        }
      }
    ]
  })

  tags = {
    Name = "${local.name_prefix}-circleci-deploy-role"
  }
}

# 3. Attach Permissions to CircleCI Role
# (Reusing permissions similar to what GitHub Actions had)

# ECR Access
resource "aws_iam_role_policy_attachment" "circleci_ecr_full" {
  role       = aws_iam_role.circleci_deploy_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryFullAccess"
}

# ECS Full Access
resource "aws_iam_role_policy_attachment" "circleci_ecs_full" {
  role       = aws_iam_role.circleci_deploy_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonECS_FullAccess"
}

# S3 Access (For artifacts/config)
resource "aws_iam_role_policy_attachment" "circleci_s3_full" {
  role       = aws_iam_role.circleci_deploy_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonS3FullAccess"
}

# 4. Output the Role ARN
output "circleci_role_arn" {
  description = "ARN of the IAM Role for CircleCI to assume"
  value       = aws_iam_role.circleci_deploy_role.arn
}
