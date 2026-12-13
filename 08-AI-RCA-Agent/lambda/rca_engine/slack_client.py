"""
slack_client.py
---------------
Posts enriched RCA notifications to a Slack channel using the Incoming Webhooks API.
The message is colour-coded by severity and includes a Jira ticket link.
"""

import json
import logging
import os
import boto3
import requests
from alert_parser import AlertEvent
from bedrock_client import RCAResult
from jira_client import JiraTicket

logger = logging.getLogger(__name__)

COLOUR_MAP = {
    "critical": "#FF0000",   # red
    "high":     "#FF6600",   # orange
    "warning":  "#FFD700",   # yellow
    "info":     "#36A64F",   # green
}

LEVEL_EMOJI = {"L1": "🔴", "L2": "🟠", "L3": "🟡"}


def _get_webhook_url(region: str) -> str:
    """Read Slack webhook URL from Secrets Manager."""
    import json as _json
    secret_name = os.environ.get("SLACK_SECRET_NAME", "ai-rca-agent/slack")
    client = boto3.client("secretsmanager", region_name=region)
    secret = client.get_secret_value(SecretId=secret_name)
    data = _json.loads(secret["SecretString"])
    return data["slack_webhook_url"]


class SlackNotifier:
    def __init__(self, region: str):
        self.webhook_url = _get_webhook_url(region)

    def notify(self, event: AlertEvent, rca: RCAResult, ticket: JiraTicket) -> None:
        colour  = COLOUR_MAP.get(event.severity.lower(), "#808080")
        emoji   = LEVEL_EMOJI.get(rca.ticket_level, "⚪")
        env_tag = event.environment.upper()

        # Build top-level header block
        header_text = f"{emoji} *[{rca.ticket_level}] [{env_tag}] {event.service}*"

        # Reasons bullets
        reasons_text = "\n".join(f"• {r}" for r in rca.failure_reasons[:3])

        # Steps bullets
        steps_text = "\n".join(f"{i+1}. {s}" for i, s in enumerate(rca.resolution_steps[:4]))

        # Immediate actions
        immediate_text = "\n".join(f"• {a}" for a in rca.immediate_actions[:2])

        # Links
        links = []
        if event.build_url:
            links.append(f"<{event.build_url}|🔧 Build Logs>")
        if event.dashboard_url:
            links.append(f"<{event.dashboard_url}|📊 Dashboard>")
        links.append(f"<{ticket.url}|🎫 Jira {ticket.key}>")
        links_text = "  |  ".join(links)

        payload = {
            "attachments": [
                {
                    "color": colour,
                    "blocks": [
                        {
                            "type": "header",
                            "text": {"type": "plain_text", "text": f"{emoji} RCA Alert — {event.source.upper()}", "emoji": True},
                        },
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": header_text},
                            "fields": [
                                {"type": "mrkdwn", "text": f"*Source:*\n{event.source.upper()}"},
                                {"type": "mrkdwn", "text": f"*Severity:*\n{event.severity.upper()}"},
                                {"type": "mrkdwn", "text": f"*Environment:*\n{env_tag}"},
                                {"type": "mrkdwn", "text": f"*Ticket Level:*\n{rca.ticket_level}"},
                                {"type": "mrkdwn", "text": f"*Service:*\n{event.service}"},
                                {"type": "mrkdwn", "text": f"*AI Confidence:*\n{rca.confidence}"},
                            ],
                        },
                        {"type": "divider"},
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": f"*🔍 Root Cause*\n{rca.root_cause}"},
                        },
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": f"*❌ Failure Reasons*\n{reasons_text}"},
                        },
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": f"*⚡ Immediate Actions*\n{immediate_text}"},
                        },
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": f"*🛠️ Resolution Steps*\n{steps_text}"},
                        },
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": f"*📉 Impact:* {rca.estimated_impact}"},
                        },
                        {"type": "divider"},
                        {
                            "type": "section",
                            "text": {"type": "mrkdwn", "text": links_text},
                        },
                    ],
                }
            ]
        }

        response = requests.post(
            self.webhook_url,
            data=json.dumps(payload),
            headers={"Content-Type": "application/json"},
            timeout=10,
        )

        if response.status_code != 200:
            logger.error(f"Slack notification failed: HTTP {response.status_code} — {response.text[:200]}")
        else:
            logger.info(f"Slack notification sent for {ticket.key}")
