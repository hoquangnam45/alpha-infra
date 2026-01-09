# --------------------------------------------------------------------------------
# CI/CD IAM Role (GitHub Actions OIDC)
# --------------------------------------------------------------------------------

# 1. OIDC Provider
resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  # Thumbprint for token.actions.githubusercontent.com 
  # (Often required by Terraform, though AWS now often handles this automatically. 
  #  This value is the thumbprint of the top intermediate CA for GitHub's certificate).
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"] 
}

