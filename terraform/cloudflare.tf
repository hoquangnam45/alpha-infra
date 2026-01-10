variable "cloudflare_api_token" {
  description = "Cloudflare API Token"
  type        = string
  sensitive   = true  
}

variable "cloudflare_account_id" {
  description = "Cloudflare Account ID"
  type        = string
}

variable "cloudflare_zone_id" {
  description = "Cloudflare Zone ID"
  type        = string
}

data "cloudflare_ip_ranges" "cloudflare" {}

provider "cloudflare" {
  api_token = var.cloudflare_api_token
}

