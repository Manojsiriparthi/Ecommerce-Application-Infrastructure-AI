"""
jira_client.py
--------------
Creates Jira tickets (L1 / L2 / L3) using the Jira REST API v3.
Ticket hierarchy:
  L1  → Epic (Critical / P1) — production-impacting incident
  L2  → Story (High / P2)    — degraded service
  L3  → Task (Medium / P3)   — non-critical warning

Credentials are read from AWS Secrets Manager at runtime.
"""

import json
import logging
import os
import boto3
import requests
from requests.auth import HTTPBasicAuth
from dataclasses import dataclass
from typing import Optional
from alert_parser import AlertEvent
from bedrock_client import RCAResult

logger = logging.getLogger(__name__)


# ---------------------------------------------------------------------------
# Jira ticket result
# ---------------------------------------------------------------------------

@dataclass
class JiraTicket:
    key: str           # e.g. OPS-123
    url: str
    ticket_level: str  # L1 | L2 | L3
    summary: str


# ---------------------------------------------------------------------------
# Secrets helper
# ---------------------------------------------------------------------------

def _get_secret(secret_name: str, region: str) -> dict:
    client = boto3.client("secretsmanager", region_name=region)
    response = client.get_secret_value(SecretId=secret_name)
    return json.loads(response["SecretString"])


# ---------------------------------------------------------------------------
# Ticket content builder
# ---------------------------------------------------------------------------

def _build_description(event: AlertEvent, rca: RCAResult) -> dict:
    """
    Returns an Atlassian Document Format (ADF) description body for Jira Cloud.
    For Jira Server / Data Center use _build_description_wiki() instead.
    """
    def heading(text: str, level: int = 2) -> dict:
        return {
            "type": "heading",
            "attrs": {"level": level},
            "content": [{"type": "text", "text": text}],
        }

    def paragraph(text: str) -> dict:
        return {
            "type": "paragraph",
            "content": [{"type": "text", "text": text}],
        }

    def bullet_list(items: list) -> dict:
        return {
            "type": "bulletList",
            "content": [
                {
                    "type": "listItem",
                    "content": [paragraph(item)],
                }
                for item in items
            ],
        }

    def ordered_list(items: list) -> dict:
        return {
            "type": "orderedList",
            "content": [
                {
                    "type": "listItem",
                    "content": [paragraph(item)],
                }
                for item in items
            ],
        }

    def code_block(text: str) -> dict:
        return {
            "type": "codeBlock",
            "attrs": {"language": "text"},
            "content": [{"type": "text", "text": text[:2000]}],
        }

    build_url_section = []
    if event.build_url:
        build_url_section = [
            paragraph(f"🔗 Build URL: {event.build_url}"),
        ]

    dashboard_section = []
    if event.dashboard_url:
        dashboard_section = [
            paragraph(f"📊 Dashboard: {event.dashboard_url}"),
        ]

    return {
        "version": 1,
        "type": "doc",
        "content": [
            heading("🚨 Incident Summary", 2),
            paragraph(f"Source: {event.source.upper()}"),
            paragraph(f"Environment: {event.environment.upper()}"),
            paragraph(f"Service: {event.service}"),
            paragraph(f"Ticket Level: {rca.ticket_level}"),
            paragraph(f"AI Confidence: {rca.confidence}"),
            *build_url_section,
            *dashboard_section,

            heading("🔍 Root Cause", 2),
            paragraph(rca.root_cause),

            heading("❌ Failure Reasons", 2),
            bullet_list(rca.failure_reasons),

            heading("⚡ Immediate Actions", 2),
            ordered_list(rca.immediate_actions),

            heading("🛠️ Resolution Steps", 2),
            ordered_list(rca.resolution_steps),

            heading("💥 Affected Components", 2),
            bullet_list(rca.affected_components),

            heading("📉 Estimated Impact", 2),
            paragraph(rca.estimated_impact),

            heading("📋 Raw Alert Data", 2),
            code_block(event.raw_logs),
        ],
    }


def _build_description_wiki(event: AlertEvent, rca: RCAResult) -> str:
    """
    Wiki markup format for Jira Server / Data Center.
    Used when JIRA_TYPE=server.
    """
    build_link = f"\n[Build URL|{event.build_url}]" if event.build_url else ""
    dashboard_link = f"\n[Dashboard|{event.dashboard_url}]" if event.dashboard_url else ""

    reasons = "\n".join(f"* {r}" for r in rca.failure_reasons)
    steps = "\n".join(f"# {s}" for s in rca.resolution_steps)
    immediate = "\n".join(f"# {a}" for a in rca.immediate_actions)
    components = ", ".join(rca.affected_components)

    return f"""
h2. 🚨 Incident Summary

*Source:* {event.source.upper()}
*Environment:* {event.environment.upper()}
*Service:* {event.service}
*Ticket Level:* {rca.ticket_level}
*AI Confidence:* {rca.confidence}{build_link}{dashboard_link}

h2. 🔍 Root Cause
{rca.root_cause}

h2. ❌ Failure Reasons
{reasons}

h2. ⚡ Immediate Actions
{immediate}

h2. 🛠️ Resolution Steps
{steps}

h2. 💥 Affected Components
{components}

h2. 📉 Estimated Impact
{rca.estimated_impact}

h2. 📋 Raw Alert Data
{{code}}
{event.raw_logs[:2000]}
{{code}}
"""


# ---------------------------------------------------------------------------
# Level → Jira issue type + label mapping
# ---------------------------------------------------------------------------

LEVEL_CONFIG = {
    "L1": {
        "issue_type": "Incident",          # Adjust to your Jira project's issue types
        "priority":   "Critical",
        "label":      "L1-Critical",
        "emoji":      "🔴",
    },
    "L2": {
        "issue_type": "Bug",
        "priority":   "High",
        "label":      "L2-High",
        "emoji":      "🟠",
    },
    "L3": {
        "issue_type": "Task",
        "priority":   "Medium",
        "label":      "L3-Medium",
        "emoji":      "🟡",
    },
}


# ---------------------------------------------------------------------------
# Jira client
# ---------------------------------------------------------------------------

class JiraClient:
    """
    Creates Jira tickets via REST API v3 (Jira Cloud) or v2 (Jira Server).
    Set JIRA_TYPE=cloud (default) or JIRA_TYPE=server in Lambda env vars.
    """

    def __init__(self, region: str):
        secret_name = os.environ.get("JIRA_SECRET_NAME", "ai-rca-agent/jira")
        secrets = _get_secret(secret_name, region)

        self.base_url    = secrets["jira_base_url"].rstrip("/")   # https://your-org.atlassian.net
        self.email       = secrets["jira_email"]
        self.api_token   = secrets["jira_api_token"]
        self.project_key = secrets.get("jira_project_key", os.environ.get("JIRA_PROJECT_KEY", "OPS"))
        self.jira_type   = os.environ.get("JIRA_TYPE", "cloud").lower()

        self.auth = HTTPBasicAuth(self.email, self.api_token)
        self.headers = {
            "Accept":       "application/json",
            "Content-Type": "application/json",
        }
        api_version = "3" if self.jira_type == "cloud" else "2"
        self.api_base = f"{self.base_url}/rest/api/{api_version}"

    def create_ticket(self, event: AlertEvent, rca: RCAResult) -> JiraTicket:
        level    = rca.ticket_level
        cfg      = LEVEL_CONFIG.get(level, LEVEL_CONFIG["L3"])
        emoji    = cfg["emoji"]

        summary = f"{emoji} [{level}] [{event.environment.upper()}] {rca.summary}"
        # Jira summary max 255 chars
        summary = summary[:255]

        if self.jira_type == "cloud":
            description_field = _build_description(event, rca)
        else:
            description_field = _build_description_wiki(event, rca)

        payload = {
            "fields": {
                "project":     {"key": self.project_key},
                "summary":     summary,
                "issuetype":   {"name": cfg["issue_type"]},
                "priority":    {"name": cfg["priority"]},
                "description": description_field,
                "labels": [
                    cfg["label"],
                    f"source-{event.source}",
                    f"env-{event.environment}",
                    "ai-rca-agent",
                    "automated",
                ],
            }
        }

        # Add custom fields if environment variables are set
        component_field = os.environ.get("JIRA_COMPONENT_FIELD")
        if component_field:
            payload["fields"][component_field] = [{"name": event.service}]

        response = requests.post(
            f"{self.api_base}/issue",
            auth=self.auth,
            headers=self.headers,
            json=payload,
            timeout=15,
        )

        if response.status_code not in (200, 201):
            logger.error(f"Jira API error {response.status_code}: {response.text[:500]}")
            raise RuntimeError(f"Jira ticket creation failed: HTTP {response.status_code}")

        data = response.json()
        ticket_key = data["key"]
        ticket_url = f"{self.base_url}/browse/{ticket_key}"

        logger.info(f"Jira {level} ticket created: {ticket_key} → {ticket_url}")

        return JiraTicket(
            key=ticket_key,
            url=ticket_url,
            ticket_level=level,
            summary=summary,
        )

    def add_comment(self, ticket_key: str, comment: str) -> None:
        """Add a follow-up comment to an existing ticket."""
        payload = {
            "body": {
                "version": 1,
                "type": "doc",
                "content": [{"type": "paragraph", "content": [{"type": "text", "text": comment}]}],
            }
            if self.jira_type == "cloud"
            else comment
        }
        response = requests.post(
            f"{self.api_base}/issue/{ticket_key}/comment",
            auth=self.auth,
            headers=self.headers,
            json=payload,
            timeout=10,
        )
        if response.status_code not in (200, 201):
            logger.warning(f"Failed to add Jira comment: HTTP {response.status_code}")
