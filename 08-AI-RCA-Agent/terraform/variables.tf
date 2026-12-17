variable "aws_region" {
  description = "AWS region for the RCA agent infrastructure"
  type        = string
  default     = "ap-south-1"
}

variable "bedrock_region" {
  description = "AWS region where Amazon Bedrock (Claude 3 Sonnet) is enabled. Must be enabled manually in AWS console first."
  type        = string
  default     = "us-east-1"  # Bedrock Claude is available in us-east-1; change if enabled in ap-south-1
}

variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "prod"
}

variable "project_name" {
  description = "Project name prefix for all resources"
  type        = string
  default     = "pip-project-ecommerce"
}

# -------------------------------------------------------------------------
# Jira configuration
# -------------------------------------------------------------------------
variable "jira_project_key" {
  description = "Jira project key where tickets will be created (e.g. OPS, INFRA, INC)"
  type        = string
  default     = "KAN"
}

variable "jira_type" {
  description = "Jira deployment type: cloud (Jira Cloud) or server (Jira Server / Data Center)"
  type        = string
  default     = "cloud"

  validation {
    condition     = contains(["cloud", "server"], var.jira_type)
    error_message = "jira_type must be 'cloud' or 'server'."
  }
}

# -------------------------------------------------------------------------
# Lambda configuration
# -------------------------------------------------------------------------
variable "lambda_timeout" {
  description = "Lambda timeout in seconds. RCA engine needs ~60s for Bedrock + Jira calls."
  type        = number
  default     = 120
}

variable "lambda_memory_mb" {
  description = "Lambda memory in MB"
  type        = number
  default     = 512
}

variable "lambda_log_retention_days" {
  description = "CloudWatch log retention for Lambda functions"
  type        = number
  default     = 30
}

# -------------------------------------------------------------------------
# Secrets (paths in AWS Secrets Manager — secrets must be pre-created)
# -------------------------------------------------------------------------
variable "jira_secret_name" {
  description = "AWS Secrets Manager secret name containing Jira credentials. Must have keys: jira_base_url, jira_email, jira_api_token, jira_project_key"
  type        = string
  default     = "ai-rca-agent/jira"
}

variable "slack_secret_name" {
  description = "AWS Secrets Manager secret name containing Slack webhook URL. Must have key: slack_webhook_url"
  type        = string
  default     = "ai-rca-agent/slack"
}

# -------------------------------------------------------------------------
# Alert routing
# -------------------------------------------------------------------------
variable "cloudwatch_alarm_arns" {
  description = "List of existing CloudWatch alarm ARNs to subscribe to the RCA SNS topic. Add the ARNs of alarms you want to route to this agent."
  type        = list(string)
  default     = []
}

variable "enable_api_gateway" {
  description = "Create API Gateway for Jenkins/Prometheus/Grafana webhook ingestion"
  type        = bool
  default     = true
}

variable "webhook_secret" {
  description = "Optional HMAC secret for Jenkins webhook signature verification. Set to empty string to disable."
  type        = string
  default     = ""
  sensitive   = true
}
