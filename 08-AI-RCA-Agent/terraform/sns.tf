# =============================================================================
# SNS — RCA Alert Topic
# =============================================================================
# Central fan-out topic. All alert sources publish here.
# The RCA Engine Lambda subscribes to this topic.
# CloudWatch alarms publish directly to this topic via alarm action.

resource "aws_sns_topic" "rca_alerts" {
  name         = "${var.project_name}-rca-alerts"
  display_name = "AI RCA Agent — Alert Ingestion"

  # Encrypt SNS messages at rest
  kms_master_key_id = "alias/aws/sns"

  tags = {
    Name = "${var.project_name}-rca-alerts"
  }
}

# Allow CloudWatch Alarms to publish to this topic
resource "aws_sns_topic_policy" "rca_alerts" {
  arn = aws_sns_topic.rca_alerts.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowCloudWatchAlarms"
        Effect = "Allow"
        Principal = {
          Service = "cloudwatch.amazonaws.com"
        }
        Action   = "sns:Publish"
        Resource = aws_sns_topic.rca_alerts.arn
        Condition = {
          ArnLike = {
            "aws:SourceArn" = "arn:aws:cloudwatch:${var.aws_region}:*:alarm:*"
          }
        }
      },
      {
        Sid    = "AllowAlertIngesterLambda"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.alert_ingester.arn
        }
        Action   = "sns:Publish"
        Resource = aws_sns_topic.rca_alerts.arn
      },
    ]
  })
}

# SNS → Lambda trigger subscription
resource "aws_sns_topic_subscription" "rca_engine_trigger" {
  topic_arn = aws_sns_topic.rca_alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.rca_engine.arn
}

# Allow SNS to invoke the RCA engine Lambda
resource "aws_lambda_permission" "sns_invoke_rca_engine" {
  statement_id  = "AllowSNSInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.rca_engine.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.rca_alerts.arn
}
