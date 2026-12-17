# =============================================================================
# main.tf — AI RCA Agent
# =============================================================================
# Resources are split into separate files:
#   iam.tf          — IAM roles and policies
#   sns.tf          — SNS topic + subscriptions
#   lambda.tf       — Lambda functions + CloudWatch alarms
#   dynamodb.tf     — Audit log table
#   api_gateway.tf  — Webhook API for Jenkins/Prometheus/Grafana
#
# This file contains only data sources and local values used across modules.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.name

  common_tags = {
    Project   = var.project_name
    Component = "ai-rca-agent"
  }
}

# =============================================================================
# Secrets Manager — placeholder secrets
# These must be pre-populated manually before deploying Lambda.
# Terraform creates the secret shells; you fill in the values.
# =============================================================================

resource "aws_secretsmanager_secret" "jira" {
  name                    = var.jira_secret_name
  description             = "Jira credentials for AI RCA agent"
  recovery_window_in_days = 7

  tags = {
    Name = var.jira_secret_name
  }

  lifecycle {
    # Prevent accidental deletion of credentials
    prevent_destroy = false
  }
}

resource "aws_secretsmanager_secret_version" "jira_placeholder" {
  secret_id = aws_secretsmanager_secret.jira.id

  # Placeholder — REPLACE with real values after deployment
  secret_string = jsonencode({
    jira_base_url     = "https://manojsiriparthi03.atlassian.net"
    jira_email        = "manojsiriparthi03@gmail.com"
    jira_api_token    = "REPLACE_WITH_REAL_API_TOKEN"
    jira_project_key  = var.jira_project_key
  })

  lifecycle {
    # Prevent Terraform from overwriting real values on subsequent applies
    ignore_changes = [secret_string]
  }
}

resource "aws_secretsmanager_secret" "slack" {
  name                    = var.slack_secret_name
  description             = "Slack webhook URL for AI RCA agent notifications"
  recovery_window_in_days = 7

  tags = {
    Name = var.slack_secret_name
  }
}

resource "aws_secretsmanager_secret_version" "slack_placeholder" {
  secret_id = aws_secretsmanager_secret.slack.id

  secret_string = jsonencode({
    slack_webhook_url = "https://hooks.slack.com/services/REPLACE/WITH/REAL_WEBHOOK"
  })

  lifecycle {
    ignore_changes = [secret_string]
  }
}
