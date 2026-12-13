"""
alert_parser.py
---------------
Normalises raw alert payloads from Jenkins, CloudWatch, Prometheus, and Grafana
into a single internal AlertEvent structure that the RCA engine consumes.
"""

import json
import re
from dataclasses import dataclass, field
from typing import Optional


# ---------------------------------------------------------------------------
# Canonical alert event
# ---------------------------------------------------------------------------

@dataclass
class AlertEvent:
    source: str                     # jenkins | cloudwatch | prometheus | grafana
    severity: str                   # critical | high | warning | info
    title: str
    description: str
    environment: str                # prod | staging | dev | unknown
    service: str                    # affected service / job name
    raw_logs: str                   # raw log / message payload (up to 8 KB)
    build_url: Optional[str] = None
    alarm_arn: Optional[str] = None
    alert_name: Optional[str] = None
    dashboard_url: Optional[str] = None
    labels: dict = field(default_factory=dict)
    annotations: dict = field(default_factory=dict)

    def ticket_level(self) -> str:
        """Return L1 / L2 / L3 based on severity + environment."""
        sev = self.severity.lower()
        env = self.environment.lower()

        if sev == "critical" or (sev in ("high", "error") and env == "prod"):
            return "L1"
        if sev in ("high", "warning") or env in ("staging", "prod"):
            return "L2"
        return "L3"

    def jira_priority(self) -> str:
        mapping = {"L1": "Critical", "L2": "High", "L3": "Medium"}
        return mapping.get(self.ticket_level(), "Medium")


# ---------------------------------------------------------------------------
# Source-specific parsers
# ---------------------------------------------------------------------------

class JenkinsParser:
    """
    Parses the JSON payload sent by the Jenkins Post-Build Webhook plugin
    or the custom Groovy shared library step in this repo.
    Expected fields: jobName, buildNumber, buildUrl, result, stageName,
                     consoleLogs, environment, services
    """

    @staticmethod
    def parse(payload: dict) -> AlertEvent:
        result = payload.get("result", "FAILURE").upper()
        severity = "critical" if result in ("FAILURE", "ABORTED") else "warning"

        env_raw = payload.get("environment", "unknown").lower()
        environment = "prod" if "prod" in env_raw else ("staging" if "stag" in env_raw else "dev")

        raw_logs = payload.get("consoleLogs", "")
        # Trim to avoid exceeding Bedrock context — keep last 6 KB
        if len(raw_logs) > 6000:
            raw_logs = "...[truncated]...\n" + raw_logs[-6000:]

        return AlertEvent(
            source="jenkins",
            severity=severity,
            title=f"Jenkins build failed: {payload.get('jobName', 'unknown')} #{payload.get('buildNumber', '?')}",
            description=(
                f"Stage '{payload.get('stageName', 'unknown')}' failed with result {result}. "
                f"Branch: {payload.get('branch', 'unknown')}."
            ),
            environment=environment,
            service=payload.get("jobName", "unknown"),
            raw_logs=raw_logs,
            build_url=payload.get("buildUrl"),
        )


class CloudWatchParser:
    """
    Parses AWS CloudWatch Alarm notifications delivered via SNS.
    The SNS message body is the standard CloudWatch alarm JSON.
    """

    @staticmethod
    def parse(payload: dict) -> AlertEvent:
        # SNS wraps the CW alarm in a 'Message' string field
        message = payload.get("Message", "{}")
        if isinstance(message, str):
            try:
                message = json.loads(message)
            except json.JSONDecodeError:
                message = {}

        alarm_name = message.get("AlarmName", payload.get("AlarmName", "unknown"))
        new_state = message.get("NewStateValue", "ALARM")
        reason = message.get("NewStateReason", "No reason provided")
        alarm_arn = message.get("AlarmArn", "")

        severity_map = {"ALARM": "critical", "INSUFFICIENT_DATA": "warning", "OK": "info"}
        severity = severity_map.get(new_state, "warning")

        # Derive environment from alarm name convention: prod-*, staging-*, dev-*
        env = "unknown"
        for tag in ("prod", "staging", "dev"):
            if tag in alarm_name.lower():
                env = tag
                break

        # Derive service from alarm name: e.g. prod-order-service-high-latency
        parts = alarm_name.lower().split("-")
        service = "-".join(parts[1:4]) if len(parts) > 2 else alarm_name

        return AlertEvent(
            source="cloudwatch",
            severity=severity,
            title=f"CloudWatch Alarm: {alarm_name} → {new_state}",
            description=reason,
            environment=env,
            service=service,
            raw_logs=json.dumps(message, indent=2)[:6000],
            alarm_arn=alarm_arn,
            alert_name=alarm_name,
        )


class PrometheusParser:
    """
    Parses Prometheus AlertManager webhook payloads.
    https://prometheus.io/docs/alerting/latest/configuration/#webhook_config
    """

    @staticmethod
    def parse(payload: dict) -> AlertEvent:
        alerts = payload.get("alerts", [{}])
        # Use first firing alert as the primary
        primary = next((a for a in alerts if a.get("status") == "firing"), alerts[0])

        labels = primary.get("labels", {})
        annotations = primary.get("annotations", {})

        alert_name = labels.get("alertname", "UnknownAlert")
        severity = labels.get("severity", "warning").lower()
        env = labels.get("env", labels.get("environment", "unknown")).lower()
        service = labels.get("job", labels.get("service", labels.get("namespace", "unknown")))

        summary = annotations.get("summary", alert_name)
        description = annotations.get("description", annotations.get("message", "No description"))

        # Build a compact representation of all firing alerts for the logs field
        all_alerts_text = json.dumps(
            [{"labels": a.get("labels", {}), "annotations": a.get("annotations", {})} for a in alerts],
            indent=2
        )[:6000]

        return AlertEvent(
            source="prometheus",
            severity=severity,
            title=f"Prometheus Alert: {alert_name}",
            description=f"{summary}\n{description}",
            environment=env,
            service=service,
            raw_logs=all_alerts_text,
            alert_name=alert_name,
            dashboard_url=annotations.get("runbook_url", annotations.get("grafanaUrl")),
            labels=labels,
            annotations=annotations,
        )


class GrafanaParser:
    """
    Parses Grafana alerting webhook payloads (Grafana 9+ unified alerting format).
    https://grafana.com/docs/grafana/latest/alerting/manage-notifications/
    """

    @staticmethod
    def parse(payload: dict) -> AlertEvent:
        # Grafana 9+ unified alerting
        alerts = payload.get("alerts", [{}])
        primary = next((a for a in alerts if a.get("status") == "firing"), alerts[0])

        labels = primary.get("labels", {})
        annotations = primary.get("annotations", {})

        alert_name = payload.get("title", labels.get("alertname", "GrafanaAlert"))
        severity = labels.get("severity", payload.get("state", "warning")).lower()
        env = labels.get("env", labels.get("environment", "unknown")).lower()
        service = labels.get("job", labels.get("service", "unknown"))

        description = payload.get("message", annotations.get("description", "No description"))
        dashboard_url = payload.get("externalURL", primary.get("dashboardURL", ""))
        panel_url = primary.get("panelURL", dashboard_url)

        raw = json.dumps(payload, indent=2)[:6000]

        return AlertEvent(
            source="grafana",
            severity=severity,
            title=f"Grafana Alert: {alert_name}",
            description=description,
            environment=env,
            service=service,
            raw_logs=raw,
            alert_name=alert_name,
            dashboard_url=panel_url,
            labels=labels,
            annotations=annotations,
        )


# ---------------------------------------------------------------------------
# Dispatcher
# ---------------------------------------------------------------------------

def parse_alert(source: str, payload: dict) -> AlertEvent:
    """
    Route the raw payload to the correct parser.
    source must be one of: jenkins | cloudwatch | prometheus | grafana
    """
    parsers = {
        "jenkins":    JenkinsParser.parse,
        "cloudwatch": CloudWatchParser.parse,
        "prometheus": PrometheusParser.parse,
        "grafana":    GrafanaParser.parse,
    }
    parser = parsers.get(source.lower())
    if not parser:
        raise ValueError(f"Unknown alert source: '{source}'. Expected one of {list(parsers.keys())}")
    return parser(payload)
