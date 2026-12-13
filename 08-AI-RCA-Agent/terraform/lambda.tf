# =============================================================================
# Lambda — RCA Engine + Alert Ingester
# =============================================================================

locals {
  rca_engine_src_dir    = "${path.module}/../lambda/rca_engine"
  alert_ingester_src_dir = "${path.module}/../lambda/alert_ingester"
}

# ---------------------------------------------------------------------------
# Package the Lambda ZIPs from local source
# (In production: use a CI/CD pipeline to build, pip-install, and package)
# ---------------------------------------------------------------------------
data "archive_file" "rca_engine" {
  type        = "zip"
  source_dir  = local.rca_engine_src_dir
  output_path = "${path.module}/.build/rca_engine.zip"

  # Exclude dev files
  excludes = [
    "__pycache__",
    "*.pyc",
    "*.pyo",
    ".pytest_cache",
    "tests",
  ]
}

data "archive_file" "alert_ingester" {
  type        = "zip"
  source_dir  = local.alert_ingester_src_dir
  output_path = "${path.module}/.build/alert_ingester.zip"

  excludes = ["__pycache__", "*.pyc"]
}

# ---------------------------------------------------------------------------
# CloudWatch Log Groups (created before Lambdas to control retention)
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "rca_engine" {
  name              = "/aws/lambda/${var.project_name}-rca-engine"
  retention_in_days = var.lambda_log_retention_days
}

resource "aws_cloudwatch_log_group" "alert_ingester" {
  name              = "/aws/lambda/${var.project_name}-alert-ingester"
  retention_in_days = var.lambda_log_retention_days
}

# ---------------------------------------------------------------------------
# RCA Engine Lambda
# ---------------------------------------------------------------------------
resource "aws_lambda_function" "rca_engine" {
  function_name = "${var.project_name}-rca-engine"
  description   = "AI RCA engine: invokes Bedrock Claude 3 Sonnet, creates Jira tickets, posts Slack notifications"
  role          = aws_iam_role.rca_engine.arn
  handler       = "lambda_function.handler"
  runtime       = "python3.12"
  timeout       = var.lambda_timeout
  memory_size   = var.lambda_memory_mb

  filename         = data.archive_file.rca_engine.output_path
  source_code_hash = data.archive_file.rca_engine.output_base64sha256

  environment {
    variables = {
      AWS_REGION_NAME   = var.aws_region
      BEDROCK_REGION    = var.bedrock_region
      JIRA_SECRET_NAME  = var.jira_secret_name
      JIRA_PROJECT_KEY  = var.jira_project_key
      JIRA_TYPE         = var.jira_type
      SLACK_SECRET_NAME = var.slack_secret_name
      DYNAMODB_TABLE    = aws_dynamodb_table.rca_audit_log.name
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.rca_engine,
    aws_iam_role_policy_attachment.rca_engine_custom,
    aws_iam_role_policy_attachment.rca_engine_basic_execution,
  ]

  tags = {
    Name = "${var.project_name}-rca-engine"
  }
}

# ---------------------------------------------------------------------------
# Alert Ingester Lambda
# ---------------------------------------------------------------------------
resource "aws_lambda_function" "alert_ingester" {
  function_name = "${var.project_name}-alert-ingester"
  description   = "Webhook ingester: accepts Jenkins/Prometheus/Grafana alerts and publishes to SNS"
  role          = aws_iam_role.alert_ingester.arn
  handler       = "lambda_function.handler"
  runtime       = "python3.12"
  timeout       = 30
  memory_size   = 256

  filename         = data.archive_file.alert_ingester.output_path
  source_code_hash = data.archive_file.alert_ingester.output_base64sha256

  environment {
    variables = {
      AWS_REGION_NAME   = var.aws_region
      RCA_SNS_TOPIC_ARN = aws_sns_topic.rca_alerts.arn
      WEBHOOK_SECRET    = var.webhook_secret
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.alert_ingester,
    aws_iam_role_policy_attachment.alert_ingester_custom,
    aws_iam_role_policy_attachment.alert_ingester_basic_execution,
    aws_sns_topic.rca_alerts,
  ]

  tags = {
    Name = "${var.project_name}-alert-ingester"
  }
}

# ---------------------------------------------------------------------------
# Lambda permission — API Gateway → Alert Ingester
# ---------------------------------------------------------------------------
resource "aws_lambda_permission" "api_gateway_invoke_ingester" {
  count = var.enable_api_gateway ? 1 : 0

  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.alert_ingester.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.rca_webhooks[0].execution_arn}/*/*"
}

# ---------------------------------------------------------------------------
# Lambda error alarm — alert if the RCA engine itself fails
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_metric_alarm" "rca_engine_errors" {
  alarm_name          = "${var.project_name}-rca-engine-errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 3
  alarm_description   = "RCA Engine Lambda is erroring — check Bedrock/Jira/Slack connectivity"
  treat_missing_data  = "notBreaching"

  dimensions = {
    FunctionName = aws_lambda_function.rca_engine.function_name
  }

  tags = {
    Name = "${var.project_name}-rca-engine-errors"
  }
}
