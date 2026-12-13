# =============================================================================
# IAM — RCA Agent Lambda execution roles + policies
# =============================================================================

# ---------------------------------------------------------------------------
# Common assume-role policy for Lambda
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# =============================================================================
# RCA Engine Lambda — execution role
# =============================================================================
resource "aws_iam_role" "rca_engine" {
  name               = "${var.project_name}-rca-engine-lambda-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json

  tags = {
    Name = "${var.project_name}-rca-engine-lambda-role"
  }
}

# Basic Lambda execution (CloudWatch Logs)
resource "aws_iam_role_policy_attachment" "rca_engine_basic_execution" {
  role       = aws_iam_role.rca_engine.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Custom policy for RCA Engine
resource "aws_iam_policy" "rca_engine" {
  name        = "${var.project_name}-rca-engine-policy"
  description = "Permissions for the AI RCA engine Lambda: Bedrock, Secrets Manager, DynamoDB, SNS"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Amazon Bedrock — invoke Claude models
      {
        Sid    = "BedrockInvokeModel"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
        ]
        Resource = [
          "arn:aws:bedrock:${var.bedrock_region}::foundation-model/anthropic.claude-3-sonnet-20240229-v1:0",
          "arn:aws:bedrock:${var.bedrock_region}::foundation-model/anthropic.claude-3-haiku-20240307-v1:0",
        ]
      },
      # Secrets Manager — read Jira + Slack credentials
      {
        Sid    = "SecretsManagerRead"
        Effect = "Allow"
        Action = [
          "secretsmanager:GetSecretValue",
          "secretsmanager:DescribeSecret",
        ]
        Resource = [
          "arn:aws:secretsmanager:${var.aws_region}:*:secret:${var.jira_secret_name}*",
          "arn:aws:secretsmanager:${var.aws_region}:*:secret:${var.slack_secret_name}*",
        ]
      },
      # DynamoDB — write audit records
      {
        Sid    = "DynamoDBAuditLog"
        Effect = "Allow"
        Action = [
          "dynamodb:PutItem",
          "dynamodb:GetItem",
          "dynamodb:Query",
          "dynamodb:Scan",
        ]
        Resource = aws_dynamodb_table.rca_audit_log.arn
      },
      # SNS — receive messages (for trigger)
      {
        Sid    = "SNSReceive"
        Effect = "Allow"
        Action = [
          "sns:ReceiveMessage",
        ]
        Resource = aws_sns_topic.rca_alerts.arn
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "rca_engine_custom" {
  role       = aws_iam_role.rca_engine.name
  policy_arn = aws_iam_policy.rca_engine.arn
}

# =============================================================================
# Alert Ingester Lambda — execution role
# =============================================================================
resource "aws_iam_role" "alert_ingester" {
  name               = "${var.project_name}-alert-ingester-lambda-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json

  tags = {
    Name = "${var.project_name}-alert-ingester-lambda-role"
  }
}

resource "aws_iam_role_policy_attachment" "alert_ingester_basic_execution" {
  role       = aws_iam_role.alert_ingester.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_policy" "alert_ingester" {
  name        = "${var.project_name}-alert-ingester-policy"
  description = "Permissions for the alert ingester Lambda: SNS publish only"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "SNSPublish"
        Effect = "Allow"
        Action = ["sns:Publish"]
        Resource = aws_sns_topic.rca_alerts.arn
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "alert_ingester_custom" {
  role       = aws_iam_role.alert_ingester.name
  policy_arn = aws_iam_policy.alert_ingester.arn
}
