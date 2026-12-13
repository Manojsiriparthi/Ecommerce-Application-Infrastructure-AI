# =============================================================================
# Outputs — values to wire into Jenkins, Prometheus, Grafana configs
# =============================================================================

output "api_gateway_webhook_base_url" {
  description = "Base URL for the webhook API. Append /webhook/jenkins, /webhook/prometheus, or /webhook/grafana"
  value       = var.enable_api_gateway ? aws_api_gateway_stage.prod[0].invoke_url : "API Gateway disabled"
}

output "jenkins_webhook_url" {
  description = "POST this URL in Jenkins Post Build Actions (HTTP Request plugin)"
  value       = var.enable_api_gateway ? "${aws_api_gateway_stage.prod[0].invoke_url}/webhook/jenkins" : "API Gateway disabled"
}

output "prometheus_webhook_url" {
  description = "Configure this as the receiver URL in Prometheus AlertManager"
  value       = var.enable_api_gateway ? "${aws_api_gateway_stage.prod[0].invoke_url}/webhook/prometheus" : "API Gateway disabled"
}

output "grafana_webhook_url" {
  description = "Configure this as the Contact Point URL in Grafana"
  value       = var.enable_api_gateway ? "${aws_api_gateway_stage.prod[0].invoke_url}/webhook/grafana" : "API Gateway disabled"
}

output "rca_sns_topic_arn" {
  description = "SNS topic ARN — add this as an alarm action to any CloudWatch alarm"
  value       = aws_sns_topic.rca_alerts.arn
}

output "rca_engine_lambda_arn" {
  description = "RCA Engine Lambda function ARN"
  value       = aws_lambda_function.rca_engine.arn
}

output "alert_ingester_lambda_arn" {
  description = "Alert Ingester Lambda function ARN"
  value       = aws_lambda_function.alert_ingester.arn
}

output "dynamodb_audit_table_name" {
  description = "DynamoDB table name for RCA audit records"
  value       = aws_dynamodb_table.rca_audit_log.name
}

output "jira_secret_arn" {
  description = "Secrets Manager ARN for Jira credentials — update with real values"
  value       = aws_secretsmanager_secret.jira.arn
}

output "slack_secret_arn" {
  description = "Secrets Manager ARN for Slack webhook URL — update with real values"
  value       = aws_secretsmanager_secret.slack.arn
}
