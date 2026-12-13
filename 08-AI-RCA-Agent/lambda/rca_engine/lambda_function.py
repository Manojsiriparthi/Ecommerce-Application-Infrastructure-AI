"""
lambda_function.py — RCA Engine Lambda
----------------------------------------
Entry point for the AI RCA engine.

This Lambda is invoked by the alert ingester via SNS or direct invocation.
It performs the full pipeline:
  1. Parse the normalised alert event
  2. Call Amazon Bedrock (Claude 3 Sonnet) for RCA
  3. Create a tiered Jira ticket (L1/L2/L3)
  4. Post Slack notification with RCA summary
  5. Write audit record to DynamoDB

Environment Variables (all required unless noted):
  AWS_REGION_NAME      — AWS region (default: ap-south-1)
  BEDROCK_REGION       — Region where Bedrock is enabled (may differ from Lambda region)
  JIRA_SECRET_NAME     — Secrets Manager secret with Jira credentials
  JIRA_PROJECT_KEY     — Jira project key (default: OPS)
  JIRA_TYPE            — cloud | server (default: cloud)
  SLACK_SECRET_NAME    — Secrets Manager secret with Slack webhook URL
  DYNAMODB_TABLE       — DynamoDB table name for audit log
"""

import json
import logging
import os
import uuid
from datetime import datetime, timezone

import boto3

from alert_parser import parse_alert, AlertEvent
from bedrock_client import BedrockRCAClient
from jira_client import JiraClient
from slack_client import SlackNotifier

# ---------------------------------------------------------------------------
# Logger
# ---------------------------------------------------------------------------
logger = logging.getLogger()
logger.setLevel(logging.INFO)

# ---------------------------------------------------------------------------
# DynamoDB audit writer
# ---------------------------------------------------------------------------

def write_audit_record(
    table_name: str,
    region: str,
    event: AlertEvent,
    rca,
    ticket,
) -> None:
    """Persist a full audit record for every RCA invocation."""
    dynamodb = boto3.resource("dynamodb", region_name=region)
    table = dynamodb.Table(table_name)

    item = {
        "incident_id":        str(uuid.uuid4()),
        "timestamp":          datetime.now(timezone.utc).isoformat(),
        "source":             event.source,
        "severity":           event.severity,
        "environment":        event.environment,
        "service":            event.service,
        "ticket_level":       rca.ticket_level,
        "jira_key":           ticket.key,
        "jira_url":           ticket.url,
        "root_cause":         rca.root_cause,
        "failure_reasons":    rca.failure_reasons,
        "resolution_steps":   rca.resolution_steps,
        "affected_components": rca.affected_components,
        "estimated_impact":   rca.estimated_impact,
        "ai_confidence":      rca.confidence,
        "title":              event.title,
        "build_url":          event.build_url or "",
        "dashboard_url":      event.dashboard_url or "",
        "ttl":                int(datetime.now(timezone.utc).timestamp()) + (90 * 86400),  # 90 days
    }

    table.put_item(Item=item)
    logger.info(f"Audit record written to DynamoDB: {item['incident_id']}")


# ---------------------------------------------------------------------------
# Main handler
# ---------------------------------------------------------------------------

def handler(event: dict, context) -> dict:
    """
    Lambda handler.

    Expected input (from SNS or direct invoke):
    {
        "source": "jenkins|cloudwatch|prometheus|grafana",
        "payload": { ... source-specific payload ... }
    }

    For SNS triggers, the Records[0].Sns.Message contains the JSON above.
    """
    region          = os.environ.get("AWS_REGION_NAME", os.environ.get("AWS_DEFAULT_REGION", "ap-south-1"))
    bedrock_region  = os.environ.get("BEDROCK_REGION", region)
    dynamo_table    = os.environ.get("DYNAMODB_TABLE", "ai-rca-audit-log")

    logger.info(f"RCA Engine invoked. Region: {region}, Bedrock region: {bedrock_region}")
    logger.info(f"Raw event: {json.dumps(event)[:500]}")

    # ------------------------------------------------------------------
    # 1. Unwrap SNS envelope if present
    # ------------------------------------------------------------------
    raw_body = event
    if "Records" in event:
        try:
            sns_message = event["Records"][0]["Sns"]["Message"]
            raw_body = json.loads(sns_message)
        except (KeyError, json.JSONDecodeError) as exc:
            logger.error(f"Failed to unwrap SNS envelope: {exc}")
            return {"statusCode": 400, "body": "Invalid SNS message format"}

    source  = raw_body.get("source", "").lower()
    payload = raw_body.get("payload", raw_body)

    if not source:
        logger.error("Missing 'source' field in event payload")
        return {"statusCode": 400, "body": "Missing 'source' field"}

    # ------------------------------------------------------------------
    # 2. Parse alert into normalised AlertEvent
    # ------------------------------------------------------------------
    try:
        alert_event: AlertEvent = parse_alert(source, payload)
        logger.info(f"Alert parsed: {alert_event.title} | Level: {alert_event.ticket_level()}")
    except ValueError as exc:
        logger.error(f"Alert parse error: {exc}")
        return {"statusCode": 400, "body": str(exc)}

    # ------------------------------------------------------------------
    # 3. Bedrock RCA analysis
    # ------------------------------------------------------------------
    try:
        bedrock_client = BedrockRCAClient(region=bedrock_region)
        rca = bedrock_client.analyse(alert_event)
        logger.info(f"RCA complete: root_cause='{rca.root_cause[:80]}...' | confidence={rca.confidence}")
    except Exception as exc:
        logger.error(f"Bedrock RCA failed: {exc}", exc_info=True)
        return {"statusCode": 500, "body": f"Bedrock RCA failed: {str(exc)}"}

    # ------------------------------------------------------------------
    # 4. Create Jira ticket (L1 / L2 / L3)
    # ------------------------------------------------------------------
    try:
        jira_client = JiraClient(region=region)
        ticket = jira_client.create_ticket(alert_event, rca)
        logger.info(f"Jira ticket created: {ticket.key} ({ticket.ticket_level})")
    except Exception as exc:
        logger.error(f"Jira ticket creation failed: {exc}", exc_info=True)
        # Non-fatal — continue to Slack notification
        ticket = None

    # ------------------------------------------------------------------
    # 5. Slack notification
    # ------------------------------------------------------------------
    if ticket:
        try:
            notifier = SlackNotifier(region=region)
            notifier.notify(alert_event, rca, ticket)
        except Exception as exc:
            logger.error(f"Slack notification failed: {exc}", exc_info=True)
            # Non-fatal

    # ------------------------------------------------------------------
    # 6. DynamoDB audit log
    # ------------------------------------------------------------------
    if ticket:
        try:
            write_audit_record(dynamo_table, region, alert_event, rca, ticket)
        except Exception as exc:
            logger.error(f"DynamoDB audit write failed: {exc}", exc_info=True)
            # Non-fatal

    # ------------------------------------------------------------------
    # 7. Return result
    # ------------------------------------------------------------------
    result = {
        "statusCode":   200,
        "source":       alert_event.source,
        "ticket_level": rca.ticket_level,
        "jira_key":     ticket.key if ticket else None,
        "jira_url":     ticket.url if ticket else None,
        "root_cause":   rca.root_cause,
        "confidence":   rca.confidence,
    }

    logger.info(f"RCA engine complete: {json.dumps(result)}")
    return result
