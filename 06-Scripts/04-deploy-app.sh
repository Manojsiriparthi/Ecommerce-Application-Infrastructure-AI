#!/usr/bin/env bash
# =============================================================================
# pip-project-ecommerce — Application Deploy / Destroy
# =============================================================================
# USAGE:
#   ./06-Scripts/04-deploy-app.sh                          # interactive menu
#   ./06-Scripts/04-deploy-app.sh prod us-east-1 latest apply
#   ./06-Scripts/04-deploy-app.sh prod us-east-1 latest destroy
#
# The script asks:
#   1) Deploy   — build images (skip if already in ECR), push, deploy to EKS
#   2) Destroy  — delete pods + ALB ingresses cleanly BEFORE terraform destroy
#                 (prevents ENI/SG conflicts during infra destroy)
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
fail()    { echo -e "${RED}[FAIL]${NC}  $1"; exit 1; }
header()  { echo -e "\n${BOLD}══ $1 ══${NC}"; }

# ── Args ─────────────────────────────────────────────────────────────────────
ENV="${1:-}"
REGION="${2:-}"
IMAGE_TAG="${3:-latest}"
PROJECT="pip-project-ecommerce"
CLUSTER_NAME="${PROJECT}-cluster"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
K8S="$REPO_ROOT/03-Kubernetes"

# ── Banner ───────────────────────────────────────────────────────────────────
clear
echo -e "${BOLD}${GREEN}"
echo "  ╔═══════════════════════════════════════════════════╗"
echo "  ║   pip-project-ecommerce — App Manager             ║"
echo "  ╚═══════════════════════════════════════════════════╝"
echo -e "${NC}"

# ── Ask environment if not provided ──────────────────────────────────────────
if [[ -z "$ENV" ]]; then
  echo -e "${YELLOW}Environment:${NC}"
  echo "  1) dev   (ap-south-1)"
  echo "  2) prod  (us-east-1)"
  echo -ne "Choice [1/2]: "
  read -r env_choice
  case "$env_choice" in
    1) ENV="dev";  REGION="ap-south-1" ;;
    2) ENV="prod"; REGION="us-east-1"  ;;
    *) fail "Invalid choice" ;;
  esac
fi

if [[ -z "$REGION" ]]; then
  case "$ENV" in
    prod) REGION="us-east-1" ;;
    *)    REGION="ap-south-1" ;;
  esac
fi

# Non-interactive when the action is passed as the 4th argument (used by 05-dr-failover.sh)
ACTION_ARG="${4:-}"
if [[ -n "$ACTION_ARG" ]]; then
  case "$ACTION_ARG" in
    apply)   ACTION="deploy" ;;
    destroy) ACTION="destroy" ;;
    *) fail "Action must be 'apply' or 'destroy'" ;;
  esac
else
  # ── Ask action ──────────────────────────────────────────────────────────────
  echo ""
  echo -e "${YELLOW}Action:${NC}"
  echo "  1) Deploy   — build/push images → deploy to EKS"
  echo "  2) Destroy  — delete pods + ALBs (run BEFORE terraform destroy)"
  echo ""
  echo -ne "Choice [1/2]: "
  read -r action_choice

  case "$action_choice" in
    1) ACTION="deploy"  ;;
    2) ACTION="destroy" ;;
    *) fail "Invalid choice" ;;
  esac

  echo ""
  echo -e "${BOLD}Environment : $ENV${NC}"
  echo -e "${BOLD}Region      : $REGION${NC}"
  echo -e "${BOLD}Action      : $ACTION${NC}"
  echo ""
  echo -ne "Confirm? [y/N]: "
  read -r confirm
  [[ "$confirm" != "y" && "$confirm" != "Y" ]] && { echo "Aborted."; exit 0; }
fi

# ── Shared setup ─────────────────────────────────────────────────────────────
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

ssm() {
  aws ssm get-parameter --name "/${PROJECT}/${ENV}/$1" \
    --region "$REGION" --query Parameter.Value --output text 2>/dev/null || echo ""
}

# ─────────────────────────────────────────────────────────────────────────────
# DEPLOY
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$ACTION" == "deploy" ]]; then

  # ── Phase 1: kubectl connect ─────────────────────────────────────────────
  header "Phase 1: Connect kubectl"
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION"
  NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep -c Ready || echo 0)
  [[ "$NODES" -eq 0 ]] && fail "No Ready nodes. Is EKS cluster up?"
  success "Connected — $NODES node(s) Ready"

  # ── Phase 2: ECR login ───────────────────────────────────────────────────
  header "Phase 2: ECR Login"
  aws ecr get-login-password --region "$REGION" | \
    docker login --username AWS --password-stdin "$ECR_REGISTRY"
  success "ECR login OK"

  # ── Phase 3: Build images (skip if already in ECR) ──────────────────────
  header "Phase 3: Build & Push Images"

  SERVICES=()
  for d in "$REPO_ROOT/02-Application-Code/services"/*/; do
    [[ -f "${d}Dockerfile" ]] && SERVICES+=("$(basename "$d")")
  done
  SERVICES+=("frontend")

  for SVC in "${SERVICES[@]}"; do
    REPO="${PROJECT}/${SVC}"
    IMAGE="${ECR_REGISTRY}/${REPO}:${IMAGE_TAG}"

    # ── Check if image already exists in ECR ─────────────────────────────
    EXISTS=$(aws ecr describe-images \
      --repository-name "$REPO" \
      --image-ids imageTag="${IMAGE_TAG}" \
      --region "$REGION" \
      --query "imageDetails[0].imageTags[0]" \
      --output text 2>/dev/null || echo "")

    if [[ -n "$EXISTS" && "$EXISTS" != "None" ]]; then
      success "  SKIP build — image already in ECR: $REPO:$IMAGE_TAG"
      continue
    fi

    # ── Image not in ECR — build and push ────────────────────────────────
    info "  Building: $SVC"
    if [[ "$SVC" == "frontend" ]]; then
      SRC="$REPO_ROOT/02-Application-Code/frontend"
    else
      SRC="$REPO_ROOT/02-Application-Code/services/$SVC"
    fi

    docker build --pull -t "$IMAGE" "$SRC"

    # Create ECR repo if missing
    aws ecr create-repository \
      --repository-name "$REPO" \
      --image-scanning-configuration scanOnPush=true \
      --region "$REGION" 2>/dev/null || true

    docker push "$IMAGE"
    success "  Pushed: $SVC"
  done

  # ── Phase 4: Patch K8s placeholders ─────────────────────────────────────
  header "Phase 4: Patch K8s manifests"

  # IRSA roles are OIDC-bound PER CLUSTER. Each EKS cluster has its own OIDC
  # provider, so the DR (us-west-2) cluster needs its OWN role whose trust
  # policy trusts the DR OIDC issuer. Using the primary role in DR causes:
  #   AccessDenied: Not authorized to perform sts:AssumeRoleWithWebIdentity
  # The DR IRSA module creates roles named "${PROJECT}-dr-services-role".
  if [[ "$REGION" == "us-west-2" ]]; then
    SERVICES_ROLE_NAME="${PROJECT}-dr-services-role"
  else
    SERVICES_ROLE_NAME="${PROJECT}-services-role"
  fi
  IRSA_ROLE_ARN=$(aws iam get-role \
    --role-name "$SERVICES_ROLE_NAME" \
    --query "Role.Arn" --output text 2>/dev/null || echo "")
  REDIS_HOST=$(ssm "redis/primary-endpoint")
  SNS_TOPIC=$(aws sns list-topics --region "$REGION" \
    --query "Topics[?contains(TopicArn,'${PROJECT}')].TopicArn|[0]" \
    --output text 2>/dev/null | tr -d '"' || echo "")
  WAF_ARN=$(ssm "waf/web-acl-arn")
  LOGS_BUCKET=$(ssm "s3/logs-bucket-name")
  SES_EMAIL=$(ssm "app/ses-from-email")
  SES_EMAIL="${SES_EMAIL:-noreply@pip-ecommerce.com}"

  PUB_IDS=$(aws ec2 describe-subnets \
    --filters "Name=tag:Name,Values=${PROJECT}-public-*" \
              "Name=tag:Environment,Values=${ENV}" \
    --query "Subnets[*].SubnetId" --output text --region "$REGION" | tr '\t' ',' || echo "")
  PRIV_IDS=$(aws ec2 describe-subnets \
    --filters "Name=tag:Name,Values=${PROJECT}-private-*" \
              "Name=tag:Environment,Values=${ENV}" \
    --query "Subnets[*].SubnetId" --output text --region "$REGION" | tr '\t' ',' || echo "")

  PUB1=$(echo "$PUB_IDS"  | cut -d, -f1)
  PUB2=$(echo "$PUB_IDS"  | cut -d, -f2)
  PUB3=$(echo "$PUB_IDS"  | cut -d, -f3)
  PRIV1=$(echo "$PRIV_IDS" | cut -d, -f1)
  PRIV2=$(echo "$PRIV_IDS" | cut -d, -f2)
  PRIV3=$(echo "$PRIV_IDS" | cut -d, -f3)

  # Patch image tags in all deployments
  for SVC in "${SERVICES[@]}"; do
    [[ "$SVC" == "frontend" ]] && \
      DEPLOY="$K8S/frontend/deployment.yaml" || \
      DEPLOY="$K8S/services/$SVC/deployment.yaml"
    [[ -f "$DEPLOY" ]] || continue
    IMAGE="${ECR_REGISTRY}/${PROJECT}/${SVC}:${IMAGE_TAG}"
    sed -i "s|<AWS_ACCOUNT_ID>|${AWS_ACCOUNT_ID}|g" "$DEPLOY"
    sed -i "s|<AWS_REGION>|${REGION}|g"              "$DEPLOY"
    sed -i "s|image:.*${PROJECT}/${SVC}:.*|image: ${IMAGE}|g" "$DEPLOY"
  done

  # Patch ServiceAccount IRSA — render to a TEMP file so the source keeps its
  # <IRSA_ROLE_ARN> placeholder. This makes the deploy idempotent and lets the
  # SAME repo deploy to either region with the correct per-region role:
  #   - us-east-1 → pip-project-ecommerce-services-role
  #   - us-west-2 → pip-project-ecommerce-dr-services-role   (selected above)
  # If we sed the source in place, the primary ARN gets burned in and a later
  # DR deploy silently re-applies the WRONG role (causes AssumeRoleWithWebIdentity
  # AccessDenied on DR pods, and any manual `kubectl annotate` gets overwritten).
  SA_RENDERED="$K8S/platform/serviceaccount.rendered.yaml"
  if [[ -n "$IRSA_ROLE_ARN" ]]; then
    sed "s|<IRSA_ROLE_ARN>|${IRSA_ROLE_ARN}|g" \
      "$K8S/platform/serviceaccount.yaml" > "$SA_RENDERED"
    info "  ServiceAccount role → $SERVICES_ROLE_NAME ($IRSA_ROLE_ARN)"
  else
    fail "Could not resolve IRSA role '$SERVICES_ROLE_NAME'. Is the IRSA module applied for region $REGION?"
  fi

  # Patch Gateway API manifests — render to TEMP files so the SOURCE keeps its placeholders.
  # CRITICAL for multi-region: subnet IDs are region-specific. If we sed the
  # source in place, the FIRST region's subnet IDs get burned into the file, and
  # a later deploy to the OTHER region re-applies those wrong (non-existent in
  # that region) subnet IDs → "InvalidSubnetID.NotFound" and the ALB never
  # provisions. The subnet vars ($PUB*/$PRIV*) are already queried per-region
  # via `--region "$REGION"` above, so rendering fresh each run stays correct.
  EI="$K8S/frontend/gateway.rendered.yaml"
  sed -e "s|<PUBLIC_SUBNET_ID_1>|${PUB1}|g" \
      -e "s|<PUBLIC_SUBNET_ID_2>|${PUB2}|g" \
      -e "s|<PUBLIC_SUBNET_ID_3>|${PUB3}|g" \
      "$K8S/frontend/gateway.yaml" > "$EI"

  II="$K8S/services/gateway-internal.rendered.yaml"
  sed -e "s|<PRIVATE_SUBNET_ID_1>|${PRIV1}|g" \
      -e "s|<PRIVATE_SUBNET_ID_2>|${PRIV2}|g" \
      -e "s|<PRIVATE_SUBNET_ID_3>|${PRIV3}|g" \
      "$K8S/services/gateway-internal.yaml" > "$II"

  info "  Ingress subnets ($REGION) → public: $PUB1,$PUB2,$PUB3 | private: $PRIV1,$PRIV2,$PRIV3"

  success "All placeholders patched"

  # ── Phase 5: Deploy to EKS ───────────────────────────────────────────────
  header "Phase 5: Deploy to EKS"

  kubectl apply -f "$K8S/namespace.yaml"
  # Apply the RENDERED ServiceAccount (has the correct per-region role ARN baked in)
  kubectl apply -f "$SA_RENDERED"

  # Check if ConfigMap already exists with a real internal ALB DNS
  # (re-deploy scenario — don't clobber a working value with "pending")
  EXISTING_INT_ALB=$(kubectl get configmap ecommerce-config \
    -n ecommerce -o jsonpath='{.data.internal_alb_dns}' 2>/dev/null || echo "")

  if [[ -n "$EXISTING_INT_ALB" && "$EXISTING_INT_ALB" != "pending" ]]; then
    INT_ALB_INIT="$EXISTING_INT_ALB"
    info "Re-deploy: keeping existing internal_alb_dns=$INT_ALB_INIT"
  else
    # First deploy — set to "pending"; Phase 7 will update it once the ALB is ready
    INT_ALB_INIT="pending"
    info "First deploy: internal_alb_dns will be updated in Phase 7 once the ALB is provisioned"
  fi

  # ConfigMap — backend services need aws_region, redis, sns immediately
  # Frontend needs internal_alb_dns but that won't be valid until after ingress is provisioned
  # We deploy frontend LAST (after ALBs), so by then ConfigMap will have the real value
  kubectl create configmap ecommerce-config \
    --namespace ecommerce \
    --from-literal=aws_region="$REGION" \
    --from-literal=redis_host="${REDIS_HOST:-placeholder}" \
    --from-literal=redis_port="6379" \
    --from-literal=sns_topic_arn="${SNS_TOPIC:-placeholder}" \
    --from-literal=internal_alb_dns="$INT_ALB_INIT" \
    --from-literal=ses_from_email="$SES_EMAIL" \
    --dry-run=client -o yaml | kubectl apply -f -

  # ── Deploy backend services FIRST (no dependency on internal ALB) ────────
  for SVC in user-service product-service cart-service \
             order-service payment-service notification-service; do
    kubectl apply -f "$K8S/services/$SVC/service.yaml"
    kubectl apply -f "$K8S/services/$SVC/deployment.yaml"
  done
  kubectl apply -f "$II"   # rendered internal Gateway (region-correct private subnets)

  # ── Do NOT deploy frontend yet — wait for internal ALB first (Phase 6b) ──
  # Frontend pod reads INTERNAL_API_URL from ConfigMap at startup.
  # We need the real ALB DNS in ConfigMap BEFORE the frontend pod starts.
  kubectl apply -f "$K8S/frontend/service.yaml"
  kubectl apply -f "$EI"  # rendered external Gateway (region-correct public subnets)

  # Admin ALB (Cognito, Terraform-managed): bind each admin Service's pods into its target group.
  # Target group ARNs are published to SSM by modules/monitoring-access. Missing optional tools
  # (e.g. Kubeshark when disabled) just skip with a warning instead of failing the deploy.
  TGB_RENDERED="$K8S/admin/target-group-bindings.rendered.yaml"
  sed -e "s|__TG_ARN_ARGOCD__|$(ssm admin/tg-arn/argocd)|g" \
      -e "s|__TG_ARN_GRAFANA__|$(ssm admin/tg-arn/grafana)|g" \
      -e "s|__TG_ARN_PROMETHEUS__|$(ssm admin/tg-arn/prometheus)|g" \
      -e "s|__TG_ARN_KIBANA__|$(ssm admin/tg-arn/kibana)|g" \
      -e "s|__TG_ARN_KUBECOST__|$(ssm admin/tg-arn/kubecost)|g" \
      -e "s|__TG_ARN_GOLDILOCKS__|$(ssm admin/tg-arn/goldilocks)|g" \
      -e "s|__TG_ARN_KUBESHARK__|$(ssm admin/tg-arn/kubeshark)|g" \
      "$K8S/admin/target-group-bindings.yaml" > "$TGB_RENDERED"
  kubectl apply -f "$TGB_RENDERED" || warn "Some admin TargetGroupBindings failed (is a tool disabled?)"

  success "Backend manifests applied — waiting for internal ALB before starting frontend"

  # ── Phase 6: Wait for backend pods ──────────────────────────────────────
  header "Phase 6: Wait for backend pods"
  for DEPLOY in user-service-deployment product-service-deployment \
                cart-service-deployment order-service-deployment \
                payment-service-deployment notification-service-deployment; do
    kubectl rollout status deployment/"$DEPLOY" \
      --namespace ecommerce --timeout=300s \
      && success "  $DEPLOY Ready" \
      || warn "  $DEPLOY timeout — check: kubectl describe deployment $DEPLOY -n ecommerce"
  done

  # ── Phase 7: Wait for ALBs, then deploy frontend ─────────────────────────
  header "Phase 7: Wait for ALBs"
  # WHY wait here:
  #   The frontend pod reads INTERNAL_API_URL from ConfigMap at startup.
  #   If we start the pod before the internal ALB DNS is available, INTERNAL_API_URL
  #   would be "pending" and all backend API calls would fail.
  #   We wait until the internal ALB hostname is assigned, update the ConfigMap,
  #   THEN start the frontend pod so it picks up the correct value on first boot.
  wait_alb() {
    local NAME="$1" DNS="" MAX=40
    info "  Waiting for gateway/$NAME to get an ALB hostname (max ~$(( MAX * 15 ))s)..." >&2
    for i in $(seq 1 $MAX); do
      DNS=$(kubectl get gateway "$NAME" -n ecommerce \
        -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || echo "")
      [[ -n "$DNS" ]] && { echo "$DNS"; return 0; }
      echo -n "  [$i/$MAX] waiting..." >&2; sleep 15; echo "" >&2
    done
    echo "" >&2
    return 1
  }

  EXT_ALB=$(wait_alb "frontend-gateway") || warn "External ALB not ready after timeout"
  INT_ALB=$(wait_alb "services-internal-gateway")  || warn "Internal ALB not ready after timeout"

  [[ -n "$EXT_ALB" ]] && success "External ALB: $EXT_ALB" || true
  [[ -n "$INT_ALB" ]] && success "Internal ALB: $INT_ALB" || true

  # ── Update ConfigMap with real internal ALB ──────────────────────────────
  # CRITICAL: Must happen BEFORE the frontend pod starts.
  # The frontend reads INTERNAL_API_URL from this ConfigMap at pod startup.
  # Next.js rewrites proxy /api/* → INTERNAL_API_URL server-side.
  if [[ -n "$INT_ALB" ]]; then
    info "Updating ConfigMap internal_alb_dns → http://$INT_ALB"
    kubectl create configmap ecommerce-config --namespace ecommerce \
      --from-literal=aws_region="$REGION" \
      --from-literal=redis_host="${REDIS_HOST:-placeholder}" \
      --from-literal=redis_port="6379" \
      --from-literal=sns_topic_arn="${SNS_TOPIC:-placeholder}" \
      --from-literal=internal_alb_dns="http://$INT_ALB" \
      --from-literal=ses_from_email="$SES_EMAIL" \
      --dry-run=client -o yaml | kubectl apply -f -
    success "ConfigMap updated with real internal ALB"

    # Persist to SSM so future re-deploys can skip the wait
    aws ssm put-parameter \
      --name "/${PROJECT}/${ENV}/alb/internal-dns" \
      --value "$INT_ALB" --type String --overwrite \
      --region "$REGION" 2>/dev/null && \
      info "  Saved to SSM: /${PROJECT}/${ENV}/alb/internal-dns" || true
  else
    # Internal ALB timed out — check SSM for a previously saved value
    SAVED_INT_ALB=$(aws ssm get-parameter \
      --name "/${PROJECT}/${ENV}/alb/internal-dns" \
      --region "$REGION" --query Parameter.Value --output text 2>/dev/null || echo "")

    if [[ -n "$SAVED_INT_ALB" && "$SAVED_INT_ALB" != "None" ]]; then
      warn "Internal ALB ingress not ready yet — using previously saved SSM value"
      INT_ALB="$SAVED_INT_ALB"
      kubectl create configmap ecommerce-config --namespace ecommerce \
        --from-literal=aws_region="$REGION" \
        --from-literal=redis_host="${REDIS_HOST:-placeholder}" \
        --from-literal=redis_port="6379" \
        --from-literal=sns_topic_arn="${SNS_TOPIC:-placeholder}" \
        --from-literal=internal_alb_dns="http://$INT_ALB" \
        --from-literal=ses_from_email="$SES_EMAIL" \
        --dry-run=client -o yaml | kubectl apply -f -
      success "ConfigMap updated with saved internal ALB: http://$INT_ALB"
    else
      warn "Could not resolve internal ALB DNS — frontend will start with internal_alb_dns=pending"
      warn "Fix: kubectl create configmap ecommerce-config -n ecommerce --from-literal=internal_alb_dns='http://<INT_ALB_DNS>' --dry-run=client -o yaml | kubectl apply -f -"
      warn "Then: kubectl rollout restart deployment/frontend-deployment -n ecommerce"
    fi
  fi

  # ── NOW deploy frontend — ConfigMap already has the correct internal ALB ──
  info "Starting frontend deployment (ConfigMap is ready)"
  kubectl apply -f "$K8S/frontend/deployment.yaml"
  kubectl apply -f "$K8S/frontend/hpa.yaml" 2>/dev/null || true

  # Wait for frontend pod
  kubectl rollout status deployment/frontend-deployment \
    --namespace ecommerce --timeout=300s \
    && success "  frontend-deployment Ready" \
    || warn "  frontend-deployment timeout — check: kubectl describe deployment frontend-deployment -n ecommerce"

  # ── Phase 8b: Route53 A-record → External ALB (no second terraform apply) ──
  # If domain is configured, create/update the A-record pointing to External ALB
  # This replaces the need for a second terraform apply
  if [[ -n "$EXT_ALB" ]]; then
    DOMAIN=$(aws ssm get-parameter \
      --name "/${PROJECT}/${ENV}/route53/domain-name" \
      --region "$REGION" --query Parameter.Value --output text 2>/dev/null || echo "")

    # Fall back: read from prod.tfvars
    [[ -z "$DOMAIN" ]] && DOMAIN=$(grep "^domain_name" \
      "$REPO_ROOT/01-Infrastructure/environments/${ENV}/${ENV}.tfvars" \
      2>/dev/null | cut -d'"' -f2 | tr -d ' ' || echo "")

    if [[ -n "$DOMAIN" && "$DOMAIN" != '""' ]]; then
      ZONE_ID=$(aws route53 list-hosted-zones \
        --query "HostedZones[?Name=='${DOMAIN}.'].Id" \
        --output text 2>/dev/null | cut -d'/' -f3 || echo "")

      if [[ -n "$ZONE_ID" && "$ZONE_ID" != "None" ]]; then
        # ALB hosted zone ID for us-east-1
        ALB_ZONE="Z35SXDOTRQ7X7K"
        [[ "$REGION" == "ap-south-1" ]] && ALB_ZONE="Z11127IXD6XFTK"

        info "Creating Route53 A-record: $DOMAIN → $EXT_ALB"

        aws route53 change-resource-record-sets \
          --hosted-zone-id "$ZONE_ID" \
          --change-batch "{
            \"Changes\": [
              {
                \"Action\": \"UPSERT\",
                \"ResourceRecordSet\": {
                  \"Name\": \"${DOMAIN}\",
                  \"Type\": \"A\",
                  \"AliasTarget\": {
                    \"HostedZoneId\": \"${ALB_ZONE}\",
                    \"DNSName\": \"${EXT_ALB}\",
                    \"EvaluateTargetHealth\": true
                  }
                }
              },
              {
                \"Action\": \"UPSERT\",
                \"ResourceRecordSet\": {
                  \"Name\": \"www.${DOMAIN}\",
                  \"Type\": \"A\",
                  \"AliasTarget\": {
                    \"HostedZoneId\": \"${ALB_ZONE}\",
                    \"DNSName\": \"${EXT_ALB}\",
                    \"EvaluateTargetHealth\": true
                  }
                }
              }
            ]
          }" \
          --region "$REGION" 2>/dev/null && \
          success "Route53 A-record created: $DOMAIN → $EXT_ALB" || \
          warn "Route53 A-record update failed (zone may not exist yet)"

        # TODO: HTTPS on the Gateway needs a LoadBalancerConfiguration listener
        # (certificateArn + HTTPS listener). Not automated yet — see Gateway manifests.
        CERT_ARN=$(aws ssm get-parameter \
          --name "/${PROJECT}/${ENV}/acm/certificate-arn" \
          --region "$REGION" --query Parameter.Value --output text 2>/dev/null || echo "")
        [[ -n "$CERT_ARN" && "$CERT_ARN" != "None" ]] && \
          warn "ACM cert found but HTTPS is not wired to the Gateway yet"
      else
        warn "Route53 hosted zone not found for $DOMAIN — run terraform apply first"
      fi
    else
      info "No domain configured — skipping Route53 A-record"
      info "To add domain: set domain_name in ${ENV}.tfvars and re-deploy"
    fi
  fi

  # ── Phase 8: Verify ──────────────────────────────────────────────────────
  header "Phase 8: Verify"
  echo ""
  echo -e "${BOLD}Pods:${NC}"
  kubectl get pods -n ecommerce

  echo ""
  echo -e "${BOLD}Gateways:${NC}"
  kubectl get gateway,httproute -n ecommerce

  echo ""
  echo -e "${BOLD}${GREEN}╔══════════════════════════════════════╗${NC}"
  echo -e "${BOLD}${GREEN}║   DEPLOYMENT COMPLETE                ║${NC}"
  echo -e "${BOLD}${GREEN}╚══════════════════════════════════════╝${NC}"
  echo ""
  [[ -n "$EXT_ALB" ]] && echo -e "  App URL: ${CYAN}http://$EXT_ALB${NC}" || \
    echo -e "  Access:  kubectl port-forward svc/frontend-service 3000:80 -n ecommerce"
  echo ""

fi

# ─────────────────────────────────────────────────────────────────────────────
# DESTROY  — clean up app BEFORE terraform destroy
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$ACTION" == "destroy" ]]; then

  header "App Destroy — cleaning up before terraform destroy"
  echo ""
  echo -e "${RED}WHY run this before terraform destroy:${NC}"
  echo "  ALBs create network interfaces (ENIs) inside your VPC."
  echo "  If you run terraform destroy without deleting the ALBs first,"
  echo "  the VPC/subnets/SGs hang because ENIs still exist."
  echo "  This step deletes the ALBs cleanly so terraform destroy completes fast."
  echo ""
  echo -ne "${YELLOW}Confirm destroy app in ${ENV}? [y/N]: ${NC}"
  read -r final_confirm
  [[ "$final_confirm" != "y" && "$final_confirm" != "Y" ]] && { echo "Aborted."; exit 0; }

  aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION" 2>/dev/null || \
    warn "Could not update kubeconfig — continuing anyway"

  # Step 1: Delete Gateways first — this tells ALB controller to delete the ALBs
  echo ""
  info "Step 1: Deleting Gateways (triggers ALB deletion in AWS)..."
  kubectl delete httproute --all -n ecommerce --timeout=60s 2>/dev/null || true
  kubectl delete gateway --all -n ecommerce --timeout=120s 2>/dev/null || true
  kubectl delete gateway --all -n default --timeout=60s   2>/dev/null || true
  kubectl delete targetgroupconfiguration --all -n ecommerce --timeout=60s 2>/dev/null || true
  kubectl delete loadbalancerconfiguration --all -n ecommerce --timeout=60s 2>/dev/null || true
  echo "Waiting 60s for ALBs to be deleted by AWS..."
  sleep 60

  # Step 2: Delete all application pods
  info "Step 2: Deleting all application pods..."
  kubectl delete deployment --all -n ecommerce --timeout=120s 2>/dev/null || true
  kubectl delete service --all -n ecommerce    --timeout=60s  2>/dev/null || true

  # Step 3: Delete namespace (removes everything remaining in ecommerce ns)
  info "Step 3: Deleting ecommerce namespace..."
  kubectl delete namespace ecommerce --timeout=120s 2>/dev/null || true

  # Step 4: Delete any leftover ENIs from ALB in this VPC
  info "Step 4: Checking for leftover ENIs..."
  VPC_ID=$(aws ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=${PROJECT}-vpc" \
    --region "$REGION" \
    --query "Vpcs[0].VpcId" --output text 2>/dev/null || echo "")

  if [[ -n "$VPC_ID" && "$VPC_ID" != "None" ]]; then
    ENI_IDS=$(aws ec2 describe-network-interfaces \
      --filters "Name=vpc-id,Values=${VPC_ID}" "Name=status,Values=available" \
      --query "NetworkInterfaces[*].NetworkInterfaceId" \
      --output text --region "$REGION" 2>/dev/null || echo "")

    if [[ -n "$ENI_IDS" ]]; then
      for ENI in $ENI_IDS; do
        aws ec2 delete-network-interface \
          --network-interface-id "$ENI" \
          --region "$REGION" 2>/dev/null && info "  Deleted ENI: $ENI" || true
      done
    else
      success "  No leftover ENIs found"
    fi
  fi

  # Step 5: Empty S3 logs bucket (versioned — must delete all versions before terraform destroy)
  info "Step 5: Emptying S3 logs bucket (versioned bucket requires this before destroy)..."
  BUCKET=$(aws ssm get-parameter \
    --name "/${PROJECT}/${ENV}/s3/logs-bucket-name" \
    --region "$REGION" \
    --query Parameter.Value \
    --output text 2>/dev/null || echo "")

  if [[ -n "$BUCKET" && "$BUCKET" != "None" ]]; then
    info "  Deleting all versions in s3://$BUCKET ..."

    # Delete all object versions
    VERSIONS=$(aws s3api list-object-versions \
      --bucket "$BUCKET" \
      --query "Versions[].{Key:Key,VersionId:VersionId}" \
      --output json 2>/dev/null || echo "[]")

    echo "$VERSIONS" | python3 -c "
import json, sys, subprocess
try:
    versions = json.load(sys.stdin)
    for v in versions:
        subprocess.run(['aws', 's3api', 'delete-object',
            '--bucket', '${BUCKET}',
            '--key', v['Key'],
            '--version-id', v['VersionId'],
            '--region', '${REGION}'], capture_output=True)
    print(f'  Deleted {len(versions)} object versions')
except: pass
" 2>/dev/null || true

    # Delete all delete markers
    MARKERS=$(aws s3api list-object-versions \
      --bucket "$BUCKET" \
      --query "DeleteMarkers[].{Key:Key,VersionId:VersionId}" \
      --output json 2>/dev/null || echo "[]")

    echo "$MARKERS" | python3 -c "
import json, sys, subprocess
try:
    markers = json.load(sys.stdin)
    for m in markers:
        subprocess.run(['aws', 's3api', 'delete-object',
            '--bucket', '${BUCKET}',
            '--key', m['Key'],
            '--version-id', m['VersionId'],
            '--region', '${REGION}'], capture_output=True)
    print(f'  Deleted {len(markers)} delete markers')
except: pass
" 2>/dev/null || true

    success "  S3 bucket emptied: $BUCKET"
  else
    info "  S3 bucket not found in SSM — skipping"
  fi

  echo ""
  echo -e "${BOLD}${GREEN}╔═══════════════════════════════════════════════╗${NC}"
  echo -e "${BOLD}${GREEN}║   APP DESTROYED — safe to run terraform destroy ║${NC}"
  echo -e "${BOLD}${GREEN}╚═══════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "Now run:"
  echo -e "  ${CYAN}cd 01-Infrastructure/environments/${ENV}${NC}"
  echo -e "  ${CYAN}terraform destroy -var-file=${ENV}.tfvars${NC}"
  echo ""

fi
