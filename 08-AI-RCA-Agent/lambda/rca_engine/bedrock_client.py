"""
bedrock_client.py
-----------------
Calls Amazon Bedrock (Claude 3 Sonnet) to perform Root Cause Analysis
on a normalised AlertEvent and returns a structured RCAResult.
"""

import json
import logging
import boto3
from dataclasses import dataclass
from typing import List
from alert_parser import AlertEvent

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# RCA result structure
# ---------------------------------------------------------------------------

@dataclass
class RCAResult:
    root_cause: str
    failure_reasons: List[str]
    resolution_steps: List[str]
    immediate_actions: List[str]   # Actions to take RIGHT NOW (L1)
    ticket_level: str              # L1 | L2 | L3
    confidence: str                # High | Medium | Low
    affected_components: List[str]
    estimated_impact: str
    summary: str                   # One-liner for Slack/Jira title


# ---------------------------------------------------------------------------
# Prompt builder
# ---------------------------------------------------------------------------

SYSTEM_PROMPT = """You are an expert Site Reliability Engineer (SRE) and DevOps architect 
with deep expertise in Kubernetes, AWS infrastructure, CI/CD pipelines, and distributed systems.

You perform Root Cause Analysis (RCA) on system failures and pipeline errors.
You ALWAYS respond with valid JSON only — no markdown fences, no preamble, no explanation outside the JSON.

Your analysis must be:
- Precise and technical
- Actionable (concrete steps, not vague advice)
- Prioritised by impact
- Based strictly on the evidence provided
"""

def build_prompt(event: AlertEvent) -> str:
    return f"""Analyse this system failure and produce a structured RCA report.

## Failure Event Details

Source:       {event.source}
Title:        {event.title}
Severity:     {event.severity}
Environment:  {event.environment}
Service:      {event.service}
Ticket Level: {event.ticket_level()}

## Description
{event.description}

## Raw Logs / Alert Data
```
{event.raw_logs}
```

## Labels & Annotations
{json.dumps({**event.labels, **event.annotations}, indent=2) if (event.labels or event.annotations) else "None"}

---

Respond ONLY with this exact JSON structure (no extra keys, no markdown):

{{
  "root_cause": "<single concise sentence identifying the root cause>",
  "failure_reasons": [
    "<reason 1 — most likely>",
    "<reason 2>",
    "<reason 3 — if applicable>"
  ],
  "resolution_steps": [
    "<step 1 — ordered by priority>",
    "<step 2>",
    "<step 3>",
    "<step 4 — if applicable>"
  ],
  "immediate_actions": [
    "<action to take within 15 minutes>",
    "<action 2 if applicable>"
  ],
  "affected_components": [
    "<component 1>",
    "<component 2 if applicable>"
  ],
  "estimated_impact": "<description of business / user impact>",
  "confidence": "High|Medium|Low",
  "summary": "<one sentence summary suitable for a Jira ticket title>"
}}
"""


# ---------------------------------------------------------------------------
# Bedrock client
# ---------------------------------------------------------------------------

class BedrockRCAClient:
    """
    Wraps Amazon Bedrock InvokeModel for Claude 3 Sonnet.
    Model ID: anthropic.claude-3-sonnet-20240229-v1:0
    Falls back to Claude 3 Haiku if Sonnet is unavailable in the region.
    """

    PRIMARY_MODEL   = "anthropic.claude-3-sonnet-20240229-v1:0"
    FALLBACK_MODEL  = "anthropic.claude-3-haiku-20240307-v1:0"

    def __init__(self, region: str):
        self.client = boto3.client("bedrock-runtime", region_name=region)
        self.region = region

    def analyse(self, event: AlertEvent) -> RCAResult:
        prompt = build_prompt(event)
        body = {
            "anthropic_version": "bedrock-2023-05-31",
            "max_tokens": 2048,
            "temperature": 0.1,       # Low temperature — factual, deterministic
            "top_p": 0.9,
            "system": SYSTEM_PROMPT,
            "messages": [
                {"role": "user", "content": prompt}
            ],
        }

        raw_response = self._invoke(body)
        return self._parse_response(raw_response, event)

    def _invoke(self, body: dict) -> str:
        """Try primary model, fall back to Haiku on ResourceNotFoundException."""
        for model_id in (self.PRIMARY_MODEL, self.FALLBACK_MODEL):
            try:
                logger.info(f"Invoking Bedrock model: {model_id}")
                response = self.client.invoke_model(
                    modelId=model_id,
                    body=json.dumps(body),
                    contentType="application/json",
                    accept="application/json",
                )
                response_body = json.loads(response["body"].read())
                content = response_body.get("content", [{}])
                text = content[0].get("text", "") if content else ""
                logger.info(f"Bedrock response received ({len(text)} chars)")
                return text
            except self.client.exceptions.ResourceNotFoundException:
                logger.warning(f"Model {model_id} not available in {self.region}, trying fallback.")
                continue
            except Exception as exc:
                logger.error(f"Bedrock invocation failed for {model_id}: {exc}")
                raise

        raise RuntimeError(f"No Bedrock model available in region {self.region}")

    @staticmethod
    def _parse_response(raw: str, event: AlertEvent) -> RCAResult:
        """
        Parse the JSON response from Claude.
        Falls back to a safe default if the model returns malformed output.
        """
        # Strip any accidental markdown fences
        raw = raw.strip()
        if raw.startswith("```"):
            raw = "\n".join(raw.split("\n")[1:])
        if raw.endswith("```"):
            raw = "\n".join(raw.split("\n")[:-1])

        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            logger.error(f"Failed to parse Bedrock JSON response: {exc}\nRaw: {raw[:500]}")
            # Return a safe fallback so the pipeline does not crash
            data = {}

        return RCAResult(
            root_cause=data.get("root_cause", "Unable to determine root cause automatically."),
            failure_reasons=data.get("failure_reasons", ["Automated RCA failed — manual investigation required."]),
            resolution_steps=data.get("resolution_steps", ["Review logs manually.", "Escalate to on-call engineer."]),
            immediate_actions=data.get("immediate_actions", ["Page on-call engineer."]),
            affected_components=data.get("affected_components", [event.service]),
            estimated_impact=data.get("estimated_impact", "Unknown impact — investigation required."),
            confidence=data.get("confidence", "Low"),
            summary=data.get("summary", event.title),
            ticket_level=event.ticket_level(),
        )
