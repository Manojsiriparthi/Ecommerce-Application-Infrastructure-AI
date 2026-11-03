#!/usr/bin/env bash
# =============================================================================
# 05 — DR failover / migration — pip-project-ecommerce
# =============================================================================
# Moves the application and its database from the PRIMARY region (us-east-1)
# to the DR region (us-west-2). No domain is configured, so the DR frontend is
# reached through its ALB hostname, which this script prints.
#
# USAGE:
#   ./06-Scripts/05-dr-failover.sh status              # global DB writer + DR cluster + DR ALB
#   ./06-Scripts/05-dr-failover.sh drill               # PLANNED switchover to DR (no data loss)
#   ./06-Scripts/05-dr-failover.sh outage              # UNPLANNED failover to DR (--allow-data-loss)
#   ./06-Scripts/05-dr-failover.sh failback            # PLANNED switchover back to PRIMARY
#
# WHEN TO USE WHICH:
#   drill    → test the DR path while primary is healthy. Safe, reversible.
#   outage   → primary region is really down. May lose the last unreplicated writes.
#   failback → primary is healthy again. Switches the DB back and redeploys there.
#
# Env overrides: PRIMARY_REGION, DR_REGION, ENV, DR_NODEGROUP_SIZE
# =============================================================================

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

ACTION="${1:-status}"
PROJECT="pip-project-ecommerce"
ENV="${ENV:-prod}"
PRIMARY_REGION="${PRIMARY_REGION:-us-east-1}"
DR_REGION="${DR_REGION:-us-west-2}"
GLOBAL_ID="${PROJECT}-global-db"
PRIMARY_CLUSTER_NAME="${PROJECT}-cluster"
DR_CLUSTER_NAME="${PROJECT}-cluster"
DR_NODEGROUP="${PROJECT}-workers"
DR_NODE_SIZE="${DR_NODEGROUP_SIZE:-3}"
APP_NAMESPACE="ecommerce"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

info()    { echo -e "${CYAN}[DR]${NC}  $1"; }
success() { echo -e "${GREEN}[DR]${NC}  ✓ $1"; }
warn()    { echo -e "${YELLOW}[DR]${NC}  ⚠ $1"; }
fail()    { echo -e "${RED}[DR]${NC}  ✗ $1"; exit 1; }
header()  { echo -e "\n${BOLD}══ $1 ══${NC}"; }

usage() {
  sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

case "$ACTION" in
  status|drill|outage|failback) ;;
  -h|--help|help) usage 0 ;;
  *) echo "Unknown action: $ACTION"; usage 1 ;;
esac

command -v aws >/dev/null     || fail "aws CLI not found"
command -v kubectl >/dev/null || fail "kubectl not found"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
  || fail "AWS credentials not configured"

# ── Look up global DB members from AWS (no guessed cluster names) ────────────
# Prints "<writer|reader> <arn>" for each member of the global cluster.
global_members() {
  aws rds describe-global-clusters \
    --global-cluster-identifier "$GLOBAL_ID" \
    --region "$PRIMARY_REGION" \
    --query 'GlobalClusters[0].GlobalClusterMembers[].[IsWriter,DBClusterArn]' \
    --output text 2>/dev/null \
  | awk '{ print ($1=="True" ? "writer" : "reader"), $2 }'
}

member_arn_in_region() {
  local region="$1"
  global_members | awk -v r=":${region}:" 'index($2, r) { print $2; exit }'
}

writer_region() {
  global_members | awk '$1=="writer" { split($2, a, ":"); print a[4]; exit }'
}

# Deploys the app stack to the DR region, then prints the reachable hostname.
deploy_dr_app() {
  header "Scaling DR worker nodes to ${DR_NODE_SIZE}"
  aws eks update-nodegroup-config \
    --cluster-name "$DR_CLUSTER_NAME" \
    --nodegroup-name "$DR_NODEGROUP" \
    --scaling-config "minSize=${DR_NODE_SIZE},maxSize=$((DR_NODE_SIZE * 2)),desiredSize=${DR_NODE_SIZE}" \
    --region "$DR_REGION" >/dev/null \
    && success "DR node group scaling to ${DR_NODE_SIZE} nodes" \
    || warn "Scale-up failed. Check: aws eks list-nodegroups --cluster-name $DR_CLUSTER_NAME --region $DR_REGION"

  header "Deploying application to ${DR_REGION}"
  # Images are per-region ECR (no replication), so the DR deploy builds and pushes them.
  "$SCRIPT_DIR/04-deploy-app.sh" "$ENV" "$DR_REGION" latest apply \
    || fail "App deploy to ${DR_REGION} failed"

  print_dr_endpoint
}

# Prints the DR frontend ALB hostname from the Gateway status.
print_dr_endpoint() {
  header "DR endpoint"
  aws eks update-kubeconfig --name "$DR_CLUSTER_NAME" --region "$DR_REGION" >/dev/null 2>&1 \
    || { warn "Cannot reach DR cluster kubeconfig"; return; }

  local host=""
  for _ in $(seq 1 20); do
    host="$(kubectl get gateway -n "$APP_NAMESPACE" \
      -o jsonpath='{.items[0].status.addresses[0].value}' 2>/dev/null)"
    [[ -n "$host" ]] && break
    sleep 15
  done

  if [[ -n "$host" ]]; then
    success "DR frontend: http://${host}"
    info "No domain is configured, so test with this ALB hostname."
  else
    warn "No ALB hostname yet. Check: kubectl get gateway -n $APP_NAMESPACE"
  fi
}

confirm_typed() {
  local word="$1" prompt="$2"
  echo -e "${YELLOW}${prompt}${NC}"
  echo -ne "Type '${word}' to continue: "
  read -r reply
  [[ "$reply" == "$word" ]] || { echo "Aborted."; exit 0; }
}

# =============================================================================
# STATUS
# =============================================================================
if [[ "$ACTION" == "status" ]]; then
  header "Global database"
  if global_members | grep -q .; then
    global_members | while read -r role arn; do
      echo "    ${role}: ${arn}"
    done
    info "Writer region: $(writer_region)"
  else
    warn "Global cluster ${GLOBAL_ID} not found in ${PRIMARY_REGION}"
  fi

  header "DR cluster (${DR_REGION})"
  aws eks describe-cluster --name "$DR_CLUSTER_NAME" --region "$DR_REGION" \
    --query 'cluster.status' --output text 2>/dev/null \
    | awk '{ print "    EKS status: " $0 }' || warn "DR EKS cluster not found"
  aws eks describe-nodegroup --cluster-name "$DR_CLUSTER_NAME" --nodegroup-name "$DR_NODEGROUP" \
    --region "$DR_REGION" --query 'nodegroup.scalingConfig.desiredSize' --output text 2>/dev/null \
    | awk '{ print "    DR desired nodes: " $0 }' || warn "DR node group not found"

  print_dr_endpoint
  exit 0
fi

# =============================================================================
# DRILL — planned switchover to DR (no data loss)
# =============================================================================
if [[ "$ACTION" == "drill" ]]; then
  header "DR drill: planned switchover ${PRIMARY_REGION} → ${DR_REGION}"
  confirm_typed "drill" "Planned switchover. Primary stays up and no data is lost. Use 'failback' to return."

  TARGET_ARN="$(member_arn_in_region "$DR_REGION")"
  [[ -n "$TARGET_ARN" ]] || fail "No global DB member found in ${DR_REGION}"

  info "Switching global DB to ${TARGET_ARN} ..."
  aws rds switchover-global-cluster \
    --global-cluster-identifier "$GLOBAL_ID" \
    --target-db-cluster-identifier "$TARGET_ARN" \
    --region "$PRIMARY_REGION" >/dev/null \
    || fail "switchover-global-cluster failed"
  success "Switchover started. Waiting for ${DR_REGION} to become the writer."

  for _ in $(seq 1 40); do
    [[ "$(writer_region)" == "$DR_REGION" ]] && break
    sleep 15
  done
  [[ "$(writer_region)" == "$DR_REGION" ]] || fail "Writer is not in ${DR_REGION} yet. Check status."
  success "${DR_REGION} is the writer"

  deploy_dr_app
  exit 0
fi

# =============================================================================
# OUTAGE — unplanned failover (primary region is down)
# =============================================================================
if [[ "$ACTION" == "outage" ]]; then
  header "Outage failover: ${PRIMARY_REGION} → ${DR_REGION}"
  confirm_typed "outage" "UNPLANNED failover. Use only when the primary region is really down. Unreplicated writes may be lost."

  TARGET_ARN="$(member_arn_in_region "$DR_REGION")"
  [[ -n "$TARGET_ARN" ]] || fail "No global DB member found in ${DR_REGION}"

  info "Failing over global DB to ${TARGET_ARN} (--allow-data-loss) ..."
  aws rds failover-global-cluster \
    --global-cluster-identifier "$GLOBAL_ID" \
    --target-db-cluster-identifier "$TARGET_ARN" \
    --allow-data-loss \
    --region "$DR_REGION" >/dev/null \
    || fail "failover-global-cluster failed"
  success "Failover started. Waiting for ${DR_REGION} to become the writer."

  for _ in $(seq 1 40); do
    [[ "$(writer_region)" == "$DR_REGION" ]] && break
    sleep 15
  done
  [[ "$(writer_region)" == "$DR_REGION" ]] || fail "Writer is not in ${DR_REGION} yet. Check status."
  success "${DR_REGION} is the writer"

  deploy_dr_app
  exit 0
fi

# =============================================================================
# FAILBACK — planned switchover back to PRIMARY
# =============================================================================
if [[ "$ACTION" == "failback" ]]; then
  header "Failback: ${DR_REGION} → ${PRIMARY_REGION}"
  confirm_typed "failback" "Planned switchover back to ${PRIMARY_REGION}. Primary must be healthy."

  TARGET_ARN="$(member_arn_in_region "$PRIMARY_REGION")"
  [[ -n "$TARGET_ARN" ]] || fail "No global DB member found in ${PRIMARY_REGION}"

  info "Switching global DB back to ${TARGET_ARN} ..."
  aws rds switchover-global-cluster \
    --global-cluster-identifier "$GLOBAL_ID" \
    --target-db-cluster-identifier "$TARGET_ARN" \
    --region "$DR_REGION" >/dev/null \
    || fail "switchover-global-cluster failed"

  for _ in $(seq 1 40); do
    [[ "$(writer_region)" == "$PRIMARY_REGION" ]] && break
    sleep 15
  done
  [[ "$(writer_region)" == "$PRIMARY_REGION" ]] || fail "Writer is not in ${PRIMARY_REGION} yet. Check status."
  success "${PRIMARY_REGION} is the writer"

  header "Redeploying application to ${PRIMARY_REGION}"
  "$SCRIPT_DIR/04-deploy-app.sh" "$ENV" "$PRIMARY_REGION" latest apply \
    || fail "App deploy to ${PRIMARY_REGION} failed"

  header "Scaling DR worker nodes down to 2"
  aws eks update-nodegroup-config \
    --cluster-name "$DR_CLUSTER_NAME" \
    --nodegroup-name "$DR_NODEGROUP" \
    --scaling-config minSize=2,maxSize=4,desiredSize=2 \
    --region "$DR_REGION" >/dev/null \
    && success "DR node group back to warm standby (2 nodes)" \
    || warn "Scale-down failed"
  exit 0
fi
