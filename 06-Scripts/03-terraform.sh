#!/usr/bin/env bash
# =============================================================================
# Terraform Apply Wrapper
# =============================================================================
# WHY THIS EXISTS:
#   The Helm provider (used by eks_addons) needs ~/.kube/config to exist
#   before Terraform initializes. On a fresh environment this file doesn't
#   exist yet because the EKS cluster hasn't been created.
#
#   Solution: Apply in two phases:
#     Phase 1: Apply everything EXCEPT eks_addons (creates EKS cluster)
#     Phase 2: Update kubeconfig (now cluster exists)
#     Phase 3: Apply eks_addons (Helm can now connect)
#
# USAGE:
#   ./06-Scripts/03-terraform.sh prod us-east-1 apply
#   ./06-Scripts/03-terraform.sh prod us-east-1 destroy
#
# Environment toggles:
#   FRESH=1     apply: delete leftover CloudWatch log groups/query definitions
#               and orphaned logs buckets from a previous destroy first
#   SNAPSHOT=1  destroy: take EBS snapshots of Backup=true volumes first
#
# Destroy order (reverse of apply):
#   1. eks_addons_dr  (DR Helm charts)
#   2. eks_addons     (primary Helm charts)
#   3. full destroy   (EKS, Aurora, ElastiCache, networking, ...)
#
# Run 04-deploy-app.sh <env> <region> latest destroy BEFORE the destroy action,
# so the ALBs are deleted and their ENIs do not block VPC teardown.
# =============================================================================

set -euo pipefail

ENV="${1:-prod}"
REGION="${2:-us-east-1}"
ACTION="${3:-apply}"
FRESH="${FRESH:-0}"
SNAPSHOT="${SNAPSHOT:-0}"
PROJECT="pip-project-ecommerce"
DR_REGION="${DR_REGION:-us-west-2}"
TF_DIR="01-Infrastructure/environments/${ENV}"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
fail()    { echo -e "${RED}[FAIL]${NC}  $1"; exit 1; }
header()  { echo -e "\n${BOLD}══ $1 ══${NC}"; }

[[ "$ACTION" == "apply" || "$ACTION" == "destroy" ]] || fail "Action must be 'apply' or 'destroy'"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

cd "$REPO_ROOT/$TF_DIR"

export TF_VAR_db_master_password="${TF_VAR_db_master_password:?Set TF_VAR_db_master_password}"
export TF_VAR_jwt_secret="${TF_VAR_jwt_secret:?Set TF_VAR_jwt_secret}"
export TF_VAR_internal_service_key="${TF_VAR_internal_service_key:?Set TF_VAR_internal_service_key}"
export TF_VAR_redis_auth_token="${TF_VAR_redis_auth_token:?Set TF_VAR_redis_auth_token}"

# ── Pre-apply cleanup (only with FRESH=1, after a full destroy) ──────────────
delete_log_groups() {
  local region="$1" prefix lg
  for prefix in "/aws/vpc/flowlogs/${PROJECT}" "/aws/eks/${PROJECT}" \
                "/aws/cloudtrail/${PROJECT}" "/aws/lambda/${PROJECT}" \
                "/aws/kinesisfirehose/${PROJECT}"; do
    for lg in $(aws logs describe-log-groups --log-group-name-prefix "$prefix" \
                  --region "$region" --query 'logGroups[].logGroupName' --output text 2>/dev/null); do
      [[ "$lg" == "None" ]] && continue
      aws logs delete-log-group --log-group-name "$lg" --region "$region" 2>/dev/null \
        && info "  deleted log group: $lg"
    done
  done
}

delete_query_definitions() {
  local region="$1" id
  for id in $(aws logs describe-query-definitions --region "$region" \
                --query "queryDefinitions[?starts_with(name, '${PROJECT}')].queryDefinitionId" \
                --output text 2>/dev/null); do
    [[ "$id" == "None" ]] && continue
    aws logs delete-query-definition --query-definition-id "$id" --region "$region" 2>/dev/null || true
  done
}

delete_logs_bucket() {
  local bucket="$1" region="$2"
  aws s3api head-bucket --bucket "$bucket" 2>/dev/null || return 0
  info "  emptying orphaned bucket: $bucket"
  aws s3 rm "s3://${bucket}" --recursive 2>/dev/null || true
  aws s3api delete-bucket --bucket "$bucket" --region "$region" 2>/dev/null || warn "  could not delete $bucket"
}

if [[ "$ACTION" == "apply" && "$FRESH" == "1" ]]; then
  header "Pre-apply cleanup (FRESH=1): leftovers from a previous destroy"
  for r in "$REGION" "$DR_REGION"; do
    info "Region $r"
    delete_log_groups "$r"
    delete_query_definitions "$r"
  done
  delete_logs_bucket "${PROJECT}-logs-prod-${ACCOUNT_ID}"    "$REGION"
  delete_logs_bucket "${PROJECT}-logs-prod-dr-${ACCOUNT_ID}" "$DR_REGION"

  GLOBAL_ID="${PROJECT}-global-db"
  if aws rds describe-global-clusters --global-cluster-identifier "$GLOBAL_ID" \
       --region "$REGION" >/dev/null 2>&1; then
    warn "Global cluster '$GLOBAL_ID' still exists. Apply will fail until it is removed."
    warn "Removing it is destructive, so run these manually after checking the members:"
    echo "    aws rds remove-from-global-cluster --global-cluster-identifier $GLOBAL_ID \\"
    echo "        --db-cluster-identifier arn:aws:rds:${DR_REGION}:${ACCOUNT_ID}:cluster:${PROJECT}-cluster-dr --region $REGION"
    echo "    aws rds remove-from-global-cluster --global-cluster-identifier $GLOBAL_ID \\"
    echo "        --db-cluster-identifier arn:aws:rds:${REGION}:${ACCOUNT_ID}:cluster:${PROJECT}-cluster --region $REGION"
    echo "    aws rds delete-global-cluster --global-cluster-identifier $GLOBAL_ID --region $REGION"
    fail "Resolve the global cluster first, then re-run."
  fi
fi

# ── Destroy path ─────────────────────────────────────────────────────────────
if [[ "$ACTION" == "destroy" ]]; then
  header "Destroy ${ENV} (${REGION} + ${DR_REGION})"
  warn "Run 04-deploy-app.sh ${ENV} ${REGION} latest destroy first if the app is still deployed."
  echo -ne "${RED}Type the environment name to confirm destroy (${ENV}): ${NC}"
  read -r confirm
  [[ "$confirm" == "$ENV" ]] || fail "Confirmation did not match. Aborted."

  if [[ "$SNAPSHOT" == "1" ]]; then
    header "EBS snapshots of Backup=true volumes"
    for r in "$REGION" "$DR_REGION"; do
      for vol in $(aws ec2 describe-volumes --region "$r" \
                     --filters "Name=tag:Backup,Values=true" "Name=tag:Project,Values=$PROJECT" \
                     --query 'Volumes[].VolumeId' --output text 2>/dev/null); do
        snap=$(aws ec2 create-snapshot --volume-id "$vol" --region "$r" \
                 --description "pre-destroy ${PROJECT} ${ENV} $(date -u +%Y%m%dT%H%M%SZ)" \
                 --query SnapshotId --output text)
        success "snapshot $snap for $vol ($r)"
      done
    done
  fi

  header "Step 1/3: DR Helm charts"
  if aws eks describe-cluster --name "${PROJECT}-cluster" --region "$DR_REGION" >/dev/null 2>&1; then
    aws eks update-kubeconfig --name "${PROJECT}-cluster" --region "$DR_REGION" >/dev/null
    terraform destroy -var-file="${ENV}.tfvars" -target=module.eks_addons_dr -auto-approve
  else
    info "No DR cluster found, skipping"
  fi

  header "Step 2/3: Primary Helm charts"
  if aws eks describe-cluster --name "${PROJECT}-cluster" --region "$REGION" >/dev/null 2>&1; then
    aws eks update-kubeconfig --name "${PROJECT}-cluster" --region "$REGION" >/dev/null
    terraform destroy -var-file="${ENV}.tfvars" -target=module.eks_addons -auto-approve
  else
    info "No primary cluster found, skipping"
  fi

  header "Step 3/3: Full destroy"
  terraform destroy -var-file="${ENV}.tfvars" -auto-approve
  success "Destroy complete"
  exit 0
fi

# ── Apply path ───────────────────────────────────────────────────────────────
# ── Phase 1: Apply everything except eks_addons ───────────────────────────────
header "Phase 1: Apply infrastructure (EKS cluster + everything except Helm charts)"
info "This creates VPC, EKS cluster, Aurora, ElastiCache, WAF, etc."
info "eks_addons is excluded because Helm needs kubeconfig to exist first."

terraform apply \
  -var-file="${ENV}.tfvars" \
  -target=module.networking \
  -target=module.security \
  -target=module.iam \
  -target=module.eks \
  -target=module.iam_irsa \
  -target=module.compute \
  -target=module.messaging \
  -target=module.aurora \
  -target=module.elasticache \
  -target=module.waf \
  -target=module.route53_acm \
  -target=module.monitoring \
  -target=module.networking_dr \
  -target=module.iam_irsa_dr \
  -target=module.eks_dr \
  -auto-approve

success "Phase 1 complete — EKS cluster created"

# ── Phase 2: Update kubeconfig ────────────────────────────────────────────────
header "Phase 2: Update kubeconfig"
aws eks update-kubeconfig \
  --name "${PROJECT}-cluster" \
  --region "$REGION"

kubectl get nodes
success "kubeconfig updated — cluster is reachable"

# ── Phase 3: Apply eks_addons (Helm charts) ───────────────────────────────────
header "Phase 3: Apply Helm charts (LB controller, autoscaler, CSI driver, etc.)"
terraform apply \
  -var-file="${ENV}.tfvars" \
  -target=module.eks_addons \
  -auto-approve

success "Phase 3 complete — Helm charts installed"

# ── Phase 4: Apply remaining (anything left) ──────────────────────────────────
header "Phase 4: Final apply (catch any remaining resources)"
terraform apply \
  -var-file="${ENV}.tfvars" \
  -auto-approve

success "All infrastructure applied successfully"

echo ""
echo -e "${BOLD}Next steps:${NC}"
echo "  1. Setup database:  ./06-Scripts/02-setup-database.sh ${ENV} ${REGION}"
echo "  2. Deploy app:      ./06-Scripts/04-deploy-app.sh ${ENV} ${REGION} latest apply"
echo ""
