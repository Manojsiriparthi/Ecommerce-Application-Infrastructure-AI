# =============================================================================
# API Gateway — Webhook Ingestion Endpoint
# =============================================================================
# Exposes three POST endpoints:
#   POST /webhook/jenkins    → Jenkins pipeline failures
#   POST /webhook/prometheus → Prometheus AlertManager
#   POST /webhook/grafana    → Grafana alerts

resource "aws_api_gateway_rest_api" "rca_webhooks" {
  count       = var.enable_api_gateway ? 1 : 0
  name        = "${var.project_name}-rca-webhooks"
  description = "AI RCA Agent — Webhook ingestion for Jenkins, Prometheus, Grafana"

  endpoint_configuration {
    types = ["REGIONAL"]
  }

  tags = {
    Name = "${var.project_name}-rca-webhooks"
  }
}

# ---------------------------------------------------------------------------
# /webhook resource
# ---------------------------------------------------------------------------
resource "aws_api_gateway_resource" "webhook" {
  count       = var.enable_api_gateway ? 1 : 0
  rest_api_id = aws_api_gateway_rest_api.rca_webhooks[0].id
  parent_id   = aws_api_gateway_rest_api.rca_webhooks[0].root_resource_id
  path_part   = "webhook"
}

# ---------------------------------------------------------------------------
# Helper: create a {source} sub-resource + POST method for each source
# ---------------------------------------------------------------------------
locals {
  webhook_sources = ["jenkins", "prometheus", "grafana"]
}

resource "aws_api_gateway_resource" "webhook_source" {
  for_each    = var.enable_api_gateway ? toset(local.webhook_sources) : toset([])
  rest_api_id = aws_api_gateway_rest_api.rca_webhooks[0].id
  parent_id   = aws_api_gateway_resource.webhook[0].id
  path_part   = each.key
}

resource "aws_api_gateway_method" "post_webhook" {
  for_each      = var.enable_api_gateway ? toset(local.webhook_sources) : toset([])
  rest_api_id   = aws_api_gateway_rest_api.rca_webhooks[0].id
  resource_id   = aws_api_gateway_resource.webhook_source[each.key].id
  http_method   = "POST"
  authorization = "NONE"   # Jenkins/Prometheus send their own auth headers

  request_parameters = {
    "method.request.header.Content-Type" = false
  }
}

resource "aws_api_gateway_integration" "lambda_integration" {
  for_each                = var.enable_api_gateway ? toset(local.webhook_sources) : toset([])
  rest_api_id             = aws_api_gateway_rest_api.rca_webhooks[0].id
  resource_id             = aws_api_gateway_resource.webhook_source[each.key].id
  http_method             = aws_api_gateway_method.post_webhook[each.key].http_method
  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = aws_lambda_function.alert_ingester.invoke_arn
}

# ---------------------------------------------------------------------------
# Deployment + Stage
# ---------------------------------------------------------------------------
resource "aws_api_gateway_deployment" "rca_webhooks" {
  count = var.enable_api_gateway ? 1 : 0

  rest_api_id = aws_api_gateway_rest_api.rca_webhooks[0].id

  # Force re-deployment when integrations change
  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_resource.webhook,
      aws_api_gateway_resource.webhook_source,
      aws_api_gateway_method.post_webhook,
      aws_api_gateway_integration.lambda_integration,
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [
    aws_api_gateway_integration.lambda_integration,
  ]
}

resource "aws_api_gateway_stage" "prod" {
  count         = var.enable_api_gateway ? 1 : 0
  deployment_id = aws_api_gateway_deployment.rca_webhooks[0].id
  rest_api_id   = aws_api_gateway_rest_api.rca_webhooks[0].id
  stage_name    = "prod"

  # Access logging
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gateway[0].arn
    format = jsonencode({
      requestId       = "$context.requestId"
      sourceIp        = "$context.identity.sourceIp"
      requestTime     = "$context.requestTime"
      protocol        = "$context.protocol"
      httpMethod      = "$context.httpMethod"
      resourcePath    = "$context.resourcePath"
      status          = "$context.status"
      responseLength  = "$context.responseLength"
      integrationError = "$context.integrationErrorMessage"
    })
  }

  tags = {
    Name = "${var.project_name}-rca-webhooks-prod"
  }
}

resource "aws_cloudwatch_log_group" "api_gateway" {
  count             = var.enable_api_gateway ? 1 : 0
  name              = "/aws/apigateway/${var.project_name}-rca-webhooks"
  retention_in_days = var.lambda_log_retention_days
}

# Method settings — throttling
resource "aws_api_gateway_method_settings" "throttle" {
  count       = var.enable_api_gateway ? 1 : 0
  rest_api_id = aws_api_gateway_rest_api.rca_webhooks[0].id
  stage_name  = aws_api_gateway_stage.prod[0].stage_name
  method_path = "*/*"

  settings {
    throttling_burst_limit = 100
    throttling_rate_limit  = 50
    logging_level          = "INFO"
    data_trace_enabled     = false
    metrics_enabled        = true
  }
}
