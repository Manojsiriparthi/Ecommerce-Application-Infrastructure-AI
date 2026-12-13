"""
lambda_function.py — Alert Ingester Lambda
-------------------------------------------
Public-facing Lambda exposed via API Gateway.
Accepts incoming webhooks from:
  - Jenkins (POST /webhook/jenkins)
  - Prometheus AlertManager (POST /webhook/prometheus)
  - Grafana (POST /webhook/grafana)
  - CloudWatch via SNS (SNS subscription, not HTTP)

Validates the payload, normalises the source field,
then publishes a message to the internal RCA SNS topic
for async processing by the RCA Engine Lambda.

CloudWatch alarms arrive via direct SNS subscription —
the SNS topic for CloudWatch routes directly to the RCA Engine Lambda,
so this ingester does NOT handle CloudWatch events.

Environment Variables:
  RCA_SNS_TOPIC_ARN   — ARN of the SNS topic that triggers the RCA engine
  AWS_REGION_NAME     — AWS region
  WEBHOOK_SECRET      — Optional HMAC secret for Jenkins payload validation
"""

import hashlib
import hmac
import json
import logging
import os
import boto3

logger = logging.getLogger()
logger.setLevel(logging.INFO)

# Source tag derived from path
PATH_TO_SOURCE = {
    "/webhook/jenkins":    "jenkins",
    "/webhook/prometheus": "prometheus",
    "/webhook/grafana":    "grafana",
}


def _verify_jenkins_signature(body: str, signature_header: str, secret: str) -> bool:
    """Verify Jenkins webhook HMAC-SHA256 signature."""
    if not signature_header or not secret:
        return True  # Skip verification if not configured
    expected = "sha256=" + hmac.new(
        secret.encode(), body.encode(), hashlib.sha256
    ).hexdigest()
    return hmac.compare_digest(expected, signature_header)


def handler(event: dict, context) -> dict:
    region        = os.environ.get("AWS_REGION_NAME", os.environ.get("AWS_DEFAULT_REGION", "ap-south-1"))
    sns_topic_arn = os.environ["RCA_SNS_TOPIC_ARN"]
    webhook_secret = os.environ.get("WEBHOOK_SECRET", "")

    # ------------------------------------------------------------------
    # 1. Identify source from API Gateway path
    # ------------------------------------------------------------------
    path   = event.get("path", event.get("rawPath", "/webhook/unknown"))
    source = PATH_TO_SOURCE.get(path)

    if not source:
        logger.warning(f"Unknown webhook path: {path}")
        return _response(400, {"error": f"Unknown path: {path}"})

    # ------------------------------------------------------------------
    # 2. Parse body
    # ------------------------------------------------------------------
    raw_body = event.get("body", "{}")
    if event.get("isBase64Encoded"):
        import base64
        raw_body = base64.b64decode(raw_body).decode("utf-8")

    if isinstance(raw_body, str):
        try:
            payload = json.loads(raw_body)
        except json.JSONDecodeError:
            logger.error("Invalid JSON body")
            return _response(400, {"error": "Invalid JSON"})
    else:
        payload = raw_body

    # ------------------------------------------------------------------
    # 3. Jenkins HMAC verification
    # ------------------------------------------------------------------
    if source == "jenkins" and webhook_secret:
        sig = (event.get("headers") or {}).get("x-jenkins-signature", "")
        if not _verify_jenkins_signature(raw_body, sig, webhook_secret):
            logger.warning("Jenkins webhook signature verification failed")
            return _response(401, {"error": "Invalid signature"})

    # ------------------------------------------------------------------
    # 4. Discard non-firing Prometheus/Grafana alerts
    # ------------------------------------------------------------------
    if source == "prometheus":
        alerts = payload.get("alerts", [])
        firing = [a for a in alerts if a.get("status") == "firing"]
        if not firing:
            logger.info("Prometheus alert received but no firing alerts — ignoring")
            return _response(200, {"message": "No firing alerts"})
        payload["alerts"] = firing  # Keep only firing

    if source == "grafana":
        status = payload.get("status", "")
        if status not in ("alerting", "firing", ""):
            logger.info(f"Grafana alert status '{status}' — ignoring")
            return _response(200, {"message": f"Status '{status}' ignored"})

    # ------------------------------------------------------------------
    # 5. Publish to SNS → RCA Engine Lambda
    # ------------------------------------------------------------------
    message = json.dumps({"source": source, "payload": payload})

    sns_client = boto3.client("sns", region_name=region)
    sns_client.publish(
        TopicArn=sns_topic_arn,
        Message=message,
        Subject=f"RCA Alert — {source.upper()}",
        MessageAttributes={
            "source": {
                "DataType":    "String",
                "StringValue": source,
            }
        },
    )

    logger.info(f"Alert ingested and published to SNS: source={source}")
    return _response(200, {"message": "Alert received and queued for RCA analysis"})


def _response(status_code: int, body: dict) -> dict:
    return {
        "statusCode": status_code,
        "headers":    {"Content-Type": "application/json"},
        "body":       json.dumps(body),
    }
