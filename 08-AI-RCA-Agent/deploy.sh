#!/usr/bin/env bash
# =============================================================================
# deploy.sh — AI RCA Agent deployment script
# =============================================================================
# Builds Lambda packages with dependencies, then runs Terraform.
# Run from the 08-AI-RCA-Agent/ directory.
#
# Prerequisites:
#   - AWS CLI configured with appropriate credentials
#   - Terraform >= 1.5 installed
#   - Python 3.12 + pip installed
#   - jq installed (for output parsing)
#
# Usage:
#   ./deploy.sh [plan|apply|destroy]
#   Default: apply
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION="${1:-apply}"
REGION="${AWS_REGION:-ap-south-1}"

echo ""
echo "╔══════════════════════════════════════════════════════╗"
echo "║   AI Bedrock RCA Agent — Deployment Script           ║"
echo "║   Action: ${ACTION}                                  ║"
echo "╚══════════════════════════════════════════════════════╝"
echo ""

# ---------------------------------------------------------------------------
# 1. Install Lambda dependencies
# ---------------------------------------------------------------------------
echo "📦 Installing Python dependencies for Lambda functions..."

# RCA Engine
RCA_SRC="${SCRIPT_DIR}/lambda/rca_engine"
echo "  → rca_engine"
pip install \
    -r "${RCA_SRC}/requirements.txt" \
    -t "${RCA_SRC}/" \
    --quiet \
    --upgrade \
    --platform manylinux2014_x86_64 \
    --python-version 3.12 \
    --only-binary=:all: \
    --implementation cp

# Alert Ingester  
INGESTER_SRC="${SCRIPT_DIR}/lambda/alert_ingester"
echo "  → alert_ingester"
pip install \
    -r "${INGESTER_SRC}/requirements.txt" \
    -t "${INGESTER_SRC}/" \
    --quiet \
    --upgrade \
    --platform manylinux2014_x86_64 \
    --python-version 3.12 \
    --only-binary=:all: \
    --implementation cp

echo "✅ Dependencies installed"

# ---------------------------------------------------------------------------
# 2. Create build directory for Terraform zip artifacts
# ---------------------------------------------------------------------------
mkdir -p "${SCRIPT_DIR}/terraform/.build"

# ---------------------------------------------------------------------------
# 3. Terraform
# ---------------------------------------------------------------------------
TF_DIR="${SCRIPT_DIR}/terraform"
echo ""
echo "🔧 Running Terraform ${ACTION}..."
echo "   Directory: ${TF_DIR}"
echo ""

cd "${TF_DIR}"

terraform init -upgrade

if [ "${ACTION}" = "plan" ]; then
    terraform plan -var="aws_region=${REGION}" -out=tfplan
    echo ""
    echo "✅ Plan complete. Review above and run: ./deploy.sh apply"

elif [ "${ACTION}" = "apply" ]; then
    terraform apply -var="aws_region=${REGION}" -auto-approve

    echo ""
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║   Deployment Complete! Webhook URLs:                 ║"
    echo "╚══════════════════════════════════════════════════════╝"
    echo ""
    echo "Jenkins webhook URL:"
    terraform output -raw jenkins_webhook_url
    echo ""
    echo ""
    echo "Prometheus AlertManager URL:"
    terraform output -raw prometheus_webhook_url
    echo ""
    echo ""
    echo "Grafana Contact Point URL:"
    terraform output -raw grafana_webhook_url
    echo ""
    echo ""
    echo "CloudWatch SNS Topic ARN (use as alarm action):"
    terraform output -raw rca_sns_topic_arn
    echo ""
    echo ""
    echo "⚠️  NEXT STEPS:"
    echo "  1. Update Jira credentials in Secrets Manager:"
    echo "     aws secretsmanager update-secret --secret-id ai-rca-agent/jira \\"
    echo "       --secret-string '{\"jira_base_url\":\"...\",\"jira_email\":\"...\",\"jira_api_token\":\"...\",\"jira_project_key\":\"OPS\"}'"
    echo ""
    echo "  2. Update Slack webhook in Secrets Manager:"
    echo "     aws secretsmanager update-secret --secret-id ai-rca-agent/slack \\"
    echo "       --secret-string '{\"slack_webhook_url\":\"https://hooks.slack.com/services/...\"}'"
    echo ""
    echo "  3. Enable Amazon Bedrock Claude 3 Sonnet in the AWS console"
    echo "     (Bedrock → Model access → Anthropic Claude 3 Sonnet)"
    echo ""
    echo "  4. Add the Jenkins webhook URL to your Jenkins pipeline"
    echo "     (see 08-AI-RCA-Agent/jenkins/Jenkinsfile-rca-integration.groovy)"
    echo ""
    echo "  5. Add the Prometheus URL to alertmanager.yaml"
    echo "     (see 08-AI-RCA-Agent/prometheus/alertmanager-config.yaml)"
    echo ""
    echo "  6. Add the Grafana URL as a Contact Point in Grafana"
    echo "     (see 08-AI-RCA-Agent/grafana/grafana-contact-point.json)"

elif [ "${ACTION}" = "destroy" ]; then
    echo "⚠️  This will destroy ALL RCA agent resources including the audit log!"
    read -r -p "Type 'yes' to confirm: " confirm
    if [ "${confirm}" = "yes" ]; then
        terraform destroy -var="aws_region=${REGION}" -auto-approve
        echo "✅ All resources destroyed"
    else
        echo "Aborted."
        exit 1
    fi
else
    echo "❌ Unknown action: ${ACTION}. Use: plan | apply | destroy"
    exit 1
fi
