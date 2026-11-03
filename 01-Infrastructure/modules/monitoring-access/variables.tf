variable "project_name" {
  description = "Project name used for resource naming and tags"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID where the admin ALB and target groups are created"
  type        = string
}

variable "public_subnet_ids" {
  description = "Public subnet IDs for the internet-facing admin ALB (at least two AZs)"
  type        = list(string)
}

variable "environment" {
  description = "Environment name (dev/prod), used in SSM parameter paths"
  type        = string
}

variable "team_emails" {
  description = "Team member emails. Each gets a Cognito account with a temporary password emailed to them."
  type        = list(string)
  default     = []
}
