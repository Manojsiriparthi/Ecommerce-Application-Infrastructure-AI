# =============================================================================
# DynamoDB — RCA Audit Log
# =============================================================================
# Stores every RCA invocation for auditability, trend analysis, and reporting.
# TTL is set to 90 days — records auto-expire.

resource "aws_dynamodb_table" "rca_audit_log" {
  name         = "${var.project_name}-rca-audit-log"
  billing_mode = "PAY_PER_REQUEST"  # No capacity planning needed
  hash_key     = "incident_id"

  attribute {
    name = "incident_id"
    type = "S"
  }

  attribute {
    name = "timestamp"
    type = "S"
  }

  attribute {
    name = "source"
    type = "S"
  }

  # GSI: query by source (jenkins, cloudwatch, prometheus, grafana)
  global_secondary_index {
    name            = "source-timestamp-index"
    hash_key        = "source"
    range_key       = "timestamp"
    projection_type = "ALL"
  }

  # TTL — records expire after 90 days
  ttl {
    attribute_name = "ttl"
    enabled        = true
  }

  # Encryption at rest with AWS-managed key
  server_side_encryption {
    enabled = true
  }

  # Point-in-time recovery
  point_in_time_recovery {
    enabled = true
  }

  tags = {
    Name = "${var.project_name}-rca-audit-log"
  }
}
