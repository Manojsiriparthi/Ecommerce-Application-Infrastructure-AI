# 08 — AI Bedrock RCA Agent

## Overview

This module deploys an **AI-powered Root Cause Analysis (RCA) agent** built on **AWS Bedrock (Claude 3 Sonnet)** that:

1. **Ingests failure events** from:
   - Jenkins pipeline webhooks
   - AWS CloudWatch Alarms (via SNS)
   - Prometheus AlertManager webhooks
   - Grafana webhooks

2. **Performs AI analysis** using Amazon Bedrock to generate:
   - Root Cause Analysis (RCA)
   - Reasons for failure (structured)
   - Possible resolution steps (prioritised)
   - Ticket severity classification (L1 / L2 / L3)

3. **Creates tiered Jira tickets** automatically:
   - **L1** — Critical / P1 (production down, data loss risk)
   - **L2** — High / P2 (degraded performance, partial outage)
   - **L3** — Medium / P3 (warning, non-critical failures)

4. **Posts enriched notifications** to Slack with RCA summary and Jira link.

---

## Architecture

```
Jenkins Webhook ──────────────────────────────────────┐
CloudWatch Alarm → SNS Topic → Lambda (ingester)       │
Prometheus AlertManager ──────────────────────────────►│
Grafana Webhook ───────────────────────────────────────┘
                                                        │
                                              Lambda (RCA engine)
                                                        │
                                              Amazon Bedrock
                                              (Claude 3 Sonnet)
                                                        │
                                    ┌───────────────────┼───────────────┐
                                    │                   │               │
                              Jira API          Slack Webhook       DynamoDB
                         (L1/L2/L3 tickets)   (notification)    (audit log)
```

---

## Directory Structure

```
08-AI-RCA-Agent/
├── README.md
├── lambda/
│   ├── rca_engine/           # Core Bedrock RCA Lambda
│   │   ├── lambda_function.py
│   │   ├── bedrock_client.py
│   │   ├── jira_client.py
│   │   ├── slack_client.py
│   │   ├── alert_parser.py
│   │   └── requirements.txt
│   └── alert_ingester/       # Webhook/SNS ingester Lambda
│       ├── lambda_function.py
│       └── requirements.txt
├── terraform/
│   ├── main.tf
│   ├── variables.tf
│   ├── outputs.tf
│   ├── iam.tf
│   ├── sns.tf
│   ├── lambda.tf
│   ├── dynamodb.tf
│   ├── api_gateway.tf
│   └── providers.tf
├── jenkins/
│   └── notify-rca-agent.groovy   # Shared library step for Jenkinsfile
└── deploy.sh
```

---

## Prerequisites

| Resource         | Details |
|-----------------|---------|
| AWS Bedrock      | Enable Claude 3 Sonnet in `ap-south-1` (or your region) |
| Jira             | API token + project key + base URL |
| Slack            | Incoming Webhook URL |
| Jenkins          | Shared library configured to call `notifyRcaAgent()` |
| Terraform        | ≥ 1.5 |

---

## Ticket Severity Matrix

| Severity | Jira Priority | Trigger Conditions |
|----------|--------------|-------------------|
| **L1** | Critical / P1 | Production pipeline fail, CRITICAL CloudWatch alarm, Prometheus `critical` label |
| **L2** | High / P2 | Staging failure, HIGH CloudWatch alarm, Prometheus `warning` with error rate > 5% |
| **L3** | Medium / P3 | Dev/QA failure, INFO alarm, test flakiness, non-critical Grafana alert |

---

## Deployment

```bash
# 1. Set secrets in AWS Secrets Manager first (see terraform/variables.tf)
# 2. Deploy infrastructure
cd 08-AI-RCA-Agent
./deploy.sh

# 3. Add Jenkins shared library (see jenkins/notify-rca-agent.groovy)
# 4. Configure Prometheus AlertManager to post to the API Gateway webhook URL
# 5. Configure Grafana notification channel to the API Gateway webhook URL
```
