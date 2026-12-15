variable "region" {
  type    = string
  default = "us-east-1"
}

variable "app_name" {
  type    = string
  default = "devops-task"
}

variable "environment" {
  type        = string
  description = "staging or production"
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "instance_type" {
  type    = string
  default = "t3.micro"
}

variable "container_image" {
  type        = string
  description = "Image the instance starts with on first boot, e.g. ghcr.io/tonmoy2208/careguide-assessment:0.1.1. CI deploys replace it later."
}

variable "log_level" {
  type    = string
  default = "INFO"
}

variable "log_retention_days" {
  type        = number
  description = "CloudWatch Logs retention. Must be a value CloudWatch accepts (7, 14, 30, ...)."
  default     = 7
}

variable "http_allowed_cidrs" {
  type        = list(string)
  description = "Who may reach the app on port 80. Restrict (or front with an ALB) for production."
  default     = ["0.0.0.0/0"]
}

variable "github_repository" {
  type        = string
  description = "OWNER/REPO allowed to assume the deploy role through GitHub OIDC."
}

variable "root_volume_gb" {
  type    = number
  default = 8
}
