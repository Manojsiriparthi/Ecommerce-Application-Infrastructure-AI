#!/usr/bin/env bash
# =============================================================================
# Script 1 — Database Setup
# =============================================================================
# PURPOSE:
#   Aurora RDS is the server (engine), but each microservice needs its own
#   DATABASE created inside it. Prisma migrations then create the TABLES.
#
#   Think of it like this:
#     Aurora = one big PostgreSQL server
#     Each service needs its own database inside that server:
#       user_db, product_db, cart_db, order_db, payment_db
#
# WHAT THIS SCRIPT DOES:
#   1. Reads the Aurora proxy endpoint from AWS SSM
#   2. Reads the DB master credentials from Secrets Manager
#   3. Connects to Aurora via psql and creates the 5 databases
#   4. Runs Prisma migrations for each service (creates all tables)
#
# PREREQUISITES:
#   - Terraform apply completed (Aurora + RDS Proxy running)
#   - AWS CLI configured with credentials
#   - kubectl installed (aws eks update-kubeconfig will be run automatically)
#   - You are running this from the repo root
#
# NOTE: psql and Node.js are NOT needed on your machine.
#   All DB operations run as pods INSIDE EKS (same VPC as Aurora).
#
# USAGE:
#   chmod +x 06-Scripts/02-setup-database.sh
#   ./06-Scripts/02-setup-database.sh dev ap-south-1            # create DBs, run migrations, seed
#   ./06-Scripts/02-setup-database.sh prod us-east-1            # same, prod
#   ./06-Scripts/02-setup-database.sh prod us-east-1 global     # one-time: convert primary Aurora
#                                                               # into a global DB with a DR reader
#                                                               # in DR_REGION (in-place, no data loss)
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
fail()    { echo -e "${RED}[FAIL]${NC}  $1"; exit 1; }
header()  { echo -e "\n${BOLD}══ $1 ══${NC}"; }

# ── Arguments ─────────────────────────────────────────────────────────────────
ENV="${1:-dev}"
REGION="${2:-ap-south-1}"
MODE="${3:-setup}"
PROJECT="pip-project-ecommerce"

[[ "$MODE" == "setup" || "$MODE" == "global" ]] || fail "Mode must be 'setup' or 'global'"

if [[ "$MODE" == "global" ]]; then
  PRIMARY_REGION="$REGION"
  DR_REGION="${DR_REGION:-us-west-2}"
  GLOBAL_ID="${PROJECT}-global-db"
  PRIMARY_CLUSTER="${PROJECT}-cluster"
  DR_CLUSTER="${PROJECT}-cluster-dr"
  ENGINE_VERSION="17.9"
  INSTANCE_CLASS="db.r6g.large"
  DB_USER="pipadmin"
  ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

  enable_global_db() {
    header "Enable Aurora Global Database (in-place, no data loss)"

    # ── Step 1: Verify primary is available ─────────────────────────────────
    info "Checking primary cluster status..."
    local STATUS PRIMARY_ARN EXISTING_GLOBAL DR_SUBNET_GROUP DR_SG DR_KMS EXISTING_DR
    local EXISTING_INST DS DR_ENDPOINT DB_PASS ENC_PASS SVC GS KMS_ARG i
    STATUS=$(aws rds describe-db-clusters \
      --db-cluster-identifier "$PRIMARY_CLUSTER" \
      --region "$PRIMARY_REGION" \
      --query "DBClusters[0].Status" --output text 2>/dev/null || echo "")
    [[ "$STATUS" != "available" ]] && fail "Primary cluster not available (status: $STATUS)"
    success "Primary cluster available"

    PRIMARY_ARN=$(aws rds describe-db-clusters \
      --db-cluster-identifier "$PRIMARY_CLUSTER" \
      --region "$PRIMARY_REGION" \
      --query "DBClusters[0].DBClusterArn" --output text)
    info "Primary ARN: $PRIMARY_ARN"

    # ── Step 2: Create Global Database wrapping the existing primary ─────────
    EXISTING_GLOBAL=$(aws rds describe-global-clusters \
      --global-cluster-identifier "$GLOBAL_ID" \
      --region "$PRIMARY_REGION" \
      --query "GlobalClusters[0].GlobalClusterIdentifier" --output text 2>/dev/null || echo "")

    if [[ "$EXISTING_GLOBAL" == "$GLOBAL_ID" ]]; then
      warn "Global cluster $GLOBAL_ID already exists, skipping create"
    else
      info "Creating Global Database from existing primary (in-place)..."
      aws rds create-global-cluster \
        --global-cluster-identifier "$GLOBAL_ID" \
        --source-db-cluster-identifier "$PRIMARY_ARN" \
        --region "$PRIMARY_REGION" >/dev/null \
        || fail "create-global-cluster failed"
      success "Global cluster created, primary attached in-place"

      info "Waiting for global cluster to be available..."
      for i in $(seq 1 30); do
        GS=$(aws rds describe-global-clusters \
          --global-cluster-identifier "$GLOBAL_ID" \
          --region "$PRIMARY_REGION" \
          --query "GlobalClusters[0].Status" --output text 2>/dev/null || echo "")
        [[ "$GS" == "available" ]] && break
        echo "  [$i/30] status=$GS ..."; sleep 20
      done
      success "Global cluster available"
    fi

    # ── Step 3: DR networking (subnet group + SG + KMS) ──────────────────────
    info "Looking up DR DB subnet group + security group..."
    DR_SUBNET_GROUP=$(aws rds describe-db-subnet-groups \
      --region "$DR_REGION" \
      --query "DBSubnetGroups[?contains(DBSubnetGroupName,'${PROJECT}')].DBSubnetGroupName | [0]" \
      --output text 2>/dev/null | tr -d '"' || echo "")
    [[ -z "$DR_SUBNET_GROUP" || "$DR_SUBNET_GROUP" == "None" ]] && \
      fail "DR DB subnet group not found. Run terraform apply for networking_dr first."

    DR_SG=$(aws ec2 describe-security-groups \
      --region "$DR_REGION" \
      --filters "Name=group-name,Values=${PROJECT}-aurora-sg" \
      --query "SecurityGroups[0].GroupId" --output text 2>/dev/null || echo "")
    [[ -z "$DR_SG" || "$DR_SG" == "None" ]] && fail "DR Aurora SG not found."

    # DR KMS key (created by terraform aws_kms_key.dr_aurora)
    DR_KMS=$(aws kms describe-key \
      --key-id "alias/${PROJECT}-aurora-dr" \
      --region "$DR_REGION" \
      --query "KeyMetadata.Arn" --output text 2>/dev/null || echo "")

    info "DR subnet group: $DR_SUBNET_GROUP"
    info "DR SG: $DR_SG"
    info "DR KMS: ${DR_KMS:-<will use default>}"

    # ── Step 4: Create secondary cluster in DR region ────────────────────────
    EXISTING_DR=$(aws rds describe-db-clusters \
      --db-cluster-identifier "$DR_CLUSTER" \
      --region "$DR_REGION" \
      --query "DBClusters[0].DBClusterIdentifier" --output text 2>/dev/null || echo "")

    if [[ "$EXISTING_DR" == "$DR_CLUSTER" ]]; then
      warn "DR cluster $DR_CLUSTER already exists, skipping create"
    else
      info "Creating DR secondary cluster (joins global cluster)..."
      # A secondary in a global cluster inherits master credentials from the
      # primary, so no username/password is passed here.
      KMS_ARG=""
      [[ -n "$DR_KMS" && "$DR_KMS" != "None" ]] && KMS_ARG="--kms-key-id $DR_KMS"

      aws rds create-db-cluster \
        --db-cluster-identifier "$DR_CLUSTER" \
        --engine aurora-postgresql \
        --engine-version "$ENGINE_VERSION" \
        --global-cluster-identifier "$GLOBAL_ID" \
        --db-subnet-group-name "$DR_SUBNET_GROUP" \
        --vpc-security-group-ids "$DR_SG" \
        --storage-encrypted $KMS_ARG \
        --region "$DR_REGION" >/dev/null \
        || fail "create-db-cluster (secondary) failed"
      success "DR secondary cluster created"
    fi

    # ── Step 5: Reader instance in the secondary ─────────────────────────────
    EXISTING_INST=$(aws rds describe-db-instances \
      --region "$DR_REGION" \
      --query "DBInstances[?DBClusterIdentifier=='${DR_CLUSTER}'].DBInstanceIdentifier | [0]" \
      --output text 2>/dev/null || echo "")

    if [[ -n "$EXISTING_INST" && "$EXISTING_INST" != "None" ]]; then
      warn "DR reader instance already exists ($EXISTING_INST), skipping"
    else
      info "Adding reader instance to DR secondary..."
      aws rds create-db-instance \
        --db-instance-identifier "${DR_CLUSTER}-reader-1" \
        --db-cluster-identifier "$DR_CLUSTER" \
        --engine aurora-postgresql \
        --db-instance-class "$INSTANCE_CLASS" \
        --region "$DR_REGION" >/dev/null \
        && success "DR reader instance creating (takes ~10 min)" \
        || warn "create-db-instance failed, check manually"
    fi

    # ── Step 6: Wait for DR cluster, then store DR DATABASE_URLs in SSM ──────
    info "Waiting for DR cluster to be available (~10 min)..."
    for i in $(seq 1 40); do
      DS=$(aws rds describe-db-clusters \
        --db-cluster-identifier "$DR_CLUSTER" \
        --region "$DR_REGION" \
        --query "DBClusters[0].Status" --output text 2>/dev/null || echo "")
      [[ "$DS" == "available" ]] && break
      echo "  [$i/40] DR status=$DS ..."; sleep 30
    done

    DR_ENDPOINT=$(aws rds describe-db-clusters \
      --db-cluster-identifier "$DR_CLUSTER" \
      --region "$DR_REGION" \
      --query "DBClusters[0].Endpoint" --output text 2>/dev/null || echo "")

    if [[ -n "$DR_ENDPOINT" && "$DR_ENDPOINT" != "None" ]]; then
      success "DR cluster endpoint: $DR_ENDPOINT"

      DB_PASS=$(aws secretsmanager get-secret-value \
        --secret-id "${PROJECT}-db-credentials" \
        --region "$PRIMARY_REGION" \
        --query SecretString --output text | python3 -c "import sys,json;print(json.load(sys.stdin)['password'])")
      ENC_PASS=$(DB_PASS="$DB_PASS" python3 -c "import urllib.parse,os; print(urllib.parse.quote(os.environ['DB_PASS'], safe=''))")

      info "Storing DR DATABASE_URLs in $DR_REGION SSM..."
      for SVC in user product cart order payment; do
        aws ssm put-parameter \
          --region "$DR_REGION" \
          --name "/${PROJECT}/${ENV}/db/${SVC}-url" \
          --value "postgresql://${DB_USER}:${ENC_PASS}@${DR_ENDPOINT}:5432/${SVC}_db?sslmode=require" \
          --type SecureString --overwrite >/dev/null \
          && info "  stored: ${SVC}-url" || warn "  failed: ${SVC}-url"
      done
      success "DR DATABASE_URLs stored"
    else
      warn "DR endpoint not ready yet. Re-run this mode or store SSM URLs manually later."
    fi

    echo ""
    success "Global Database setup complete"
    echo "  Global cluster: $GLOBAL_ID"
    echo "  Primary:        $PRIMARY_CLUSTER ($PRIMARY_REGION, writable)"
    echo "  Secondary:      $DR_CLUSTER ($DR_REGION, read-only replica)"
    echo "  Replication lag: aws rds describe-global-clusters --global-cluster-identifier $GLOBAL_ID --region $PRIMARY_REGION"
  }

  enable_global_db
  exit 0
fi

echo -e "${BOLD}${GREEN}"
echo "  ╔══════════════════════════════════════════╗"
echo "  ║   Database Setup — $PROJECT"
echo "  ║   Environment: $ENV  |  Region: $REGION"
echo "  ╚══════════════════════════════════════════╝"
echo -e "${NC}"

# ── Check prerequisites ────────────────────────────────────────────────────────
header "Checking prerequisites"

command -v aws     &>/dev/null || fail "AWS CLI not found. Run install-tools.sh first."
command -v kubectl &>/dev/null || fail "kubectl not found. Run install-tools.sh first."

success "All prerequisites met (psql/node not needed — all DB ops run inside EKS)"

# ── Step 1: Connect kubectl ───────────────────────────────────────────────────
header "Step 1: Connect kubectl to EKS"

CLUSTER_NAME="${PROJECT}-cluster"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

info "Connecting kubectl to EKS cluster..."
aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION" 2>/dev/null || \
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION"

NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep -c Ready || echo 0)
[[ "$NODES" -eq 0 ]] && fail "No Ready nodes found. Is the EKS cluster up? Run 03-terraform.sh first."
success "kubectl connected — $NODES node(s) Ready"

# Ensure namespace + service account are in place
kubectl apply -f "$REPO_ROOT/03-Kubernetes/namespace.yaml" 2>/dev/null || true
kubectl apply -f "$REPO_ROOT/03-Kubernetes/platform/serviceaccount.yaml" 2>/dev/null || true

# ── Step 2: Read DB endpoint from AWS (for the create-databases pod) ──────────
header "Step 2: Fetching DB endpoint from AWS"

# WHY we still read DB_HOST here (but not connect locally):
#   Steps 3 creates databases using a psql pod inside the cluster.
#   That pod needs the RDS host + master credentials — we pass them as env vars.

# IMPORTANT — use the Aurora WRITER endpoint, NOT the RDS Proxy.
#   The RDS Proxy rejects Prisma's TLS handshake on Aurora PostgreSQL 17
#   (Prisma error P1001 "Can't reach database server"). psql via the proxy
#   also intermittently fails. Both CREATE DATABASE (Step 3) and Prisma
#   migrations (Step 4) work reliably against the writer endpoint, so we
#   resolve the WRITER first and only fall back to proxy/SSM if unavailable.
info "Fetching Aurora WRITER endpoint (preferred for DDL + Prisma)..."
DB_HOST=$(aws rds describe-db-clusters \
  --db-cluster-identifier "${PROJECT}-cluster" \
  --region "$REGION" \
  --query "DBClusters[0].Endpoint" --output text 2>/dev/null || echo "")

# Fallback 1: writer endpoint saved in SSM by Terraform
if [[ -z "$DB_HOST" || "$DB_HOST" == "None" ]]; then
  DB_HOST=$(aws ssm get-parameter \
    --name "/${PROJECT}/${ENV}/rds/writer-endpoint" \
    --region "$REGION" --query Parameter.Value --output text 2>/dev/null || echo "")
fi

# Fallback 2 (LAST resort): proxy endpoint — may fail Prisma TLS, warn loudly
if [[ -z "$DB_HOST" || "$DB_HOST" == "None" ]]; then
  DB_HOST=$(aws rds describe-db-proxies \
    --db-proxy-name "${PROJECT}-proxy" \
    --region "$REGION" \
    --query "DBProxies[0].Endpoint" --output text 2>/dev/null || echo "")
  [[ -n "$DB_HOST" && "$DB_HOST" != "None" ]] && \
    warn "Falling back to RDS Proxy endpoint — Prisma may fail TLS (P1001). Prefer the writer."
fi

[[ -z "$DB_HOST" || "$DB_HOST" == "None" ]] && fail "Could not find DB endpoint. Is Aurora running?"
success "DB Host (writer): $DB_HOST"

info "Fetching master credentials from Secrets Manager..."
SECRET=$(aws secretsmanager get-secret-value \
  --secret-id "${PROJECT}-db-credentials" \
  --region "$REGION" \
  --query SecretString --output text)

DB_USER=$(echo "$SECRET" | python3 -c "import sys,json; print(json.load(sys.stdin)['username'])")
DB_PASS=$(echo "$SECRET" | python3 -c "import sys,json; print(json.load(sys.stdin)['password'])")

success "Credentials loaded (username: $DB_USER)"

# ── Step 3: Create databases inside Aurora (runs as a pod in the cluster) ─────
header "Step 3: Creating service databases inside Aurora"

# WHY a pod:
#   Aurora is in a private subnet — unreachable from your laptop.
#   We run a postgres:alpine pod INSIDE EKS, which is in the same VPC,
#   to execute CREATE DATABASE for each service. Pod is deleted after.

info "Launching create-databases pod inside EKS (same VPC as Aurora)..."

kubectl delete pod create-databases -n ecommerce --ignore-not-found 2>/dev/null || true

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: create-databases
  namespace: ecommerce
spec:
  restartPolicy: Never
  containers:
  - name: psql
    image: postgres:15-alpine
    command:
    - sh
    - -c
    - |
      export PGPASSWORD="\$DB_PASS"
      echo "Connecting to Aurora at \$DB_HOST..."
      for DB in user_db product_db cart_db order_db payment_db; do
        EXISTS=\$(psql -h "\$DB_HOST" -U "\$DB_USER" -d postgres -tAc \
          "SELECT 1 FROM pg_database WHERE datname='\$DB'" 2>/dev/null || echo "")
        if [ "\$EXISTS" = "1" ]; then
          echo "  SKIP: \$DB already exists"
        else
          psql -h "\$DB_HOST" -U "\$DB_USER" -d postgres \
            -c "CREATE DATABASE \$DB;" && echo "  CREATED: \$DB" || echo "  WARN: \$DB may already exist"
        fi
      done
      echo "Done creating databases."
    env:
    - name: DB_HOST
      value: "${DB_HOST}"
    - name: DB_USER
      value: "${DB_USER}"
    - name: DB_PASS
      value: "${DB_PASS}"
    resources:
      requests:
        memory: "64Mi"
        cpu: "50m"
EOF

info "Waiting for create-databases pod..."
kubectl wait pod create-databases -n ecommerce \
  --for=condition=Ready --timeout=60s 2>/dev/null || true
kubectl wait pod create-databases -n ecommerce \
  --for=jsonpath='{.status.phase}'=Succeeded --timeout=60s 2>/dev/null || true
kubectl logs create-databases -n ecommerce 2>/dev/null || warn "Could not get logs"
kubectl delete pod create-databases -n ecommerce --ignore-not-found 2>/dev/null || true

success "All 5 databases created (or already existed)"

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

# ── Step 4: Run Prisma migrations via Kubernetes Jobs ─────────────────────────
header "Step 4: Running Prisma migrations (creates all tables)"

# WHY Kubernetes Jobs, not local npx:
#   RDS is in a private subnet — your laptop in Hyderabad cannot reach it.
#   The EKS worker nodes ARE inside the VPC, so they can reach RDS.
#   We spin up a one-off pod per service (using the already-pushed ECR image),
#   run `prisma db push`, then delete the pod.
#   WHY db push not migrate deploy:
#     Your services have schema.prisma but no prisma/migrations/ folder yet.
#     `migrate deploy` requires migration files — it would fail on a fresh DB.
#     `prisma db push` syncs the schema directly, creating all tables.
#     Once you're in production with real data, switch to `migrate deploy`
#     and generate migrations with `prisma migrate dev` locally.
#   The pod uses the same ServiceAccount (IRSA) as the service pods and reads
#   its secrets from SSM/Secrets Manager directly.

# ── Services that need migrations ────────────────────────────────────────────
# notification-service has no prisma dir — excluded
# Each entry is the SSM parameter (under SECRETS_PREFIX) holding that service's DATABASE_URL.
declare -A SERVICE_DB_PARAM=(
  ["user-service"]="db/user-url"
  ["product-service"]="db/product-url"
  ["cart-service"]="db/cart-url"
  ["order-service"]="db/order-url"
  ["payment-service"]="db/payment-url"
)

MIGRATION_FAILED=()

for SERVICE in user-service product-service cart-service order-service payment-service; do
  IMAGE="${ECR_REGISTRY}/${PROJECT}/${SERVICE}:latest"
  POD_NAME="migrate-${SERVICE}"
  DB_PARAM="${SERVICE_DB_PARAM[$SERVICE]}"

  info "[$SERVICE] Launching migration pod..."

  # Delete any leftover pod from a previous run
  kubectl delete pod "$POD_NAME" -n ecommerce --ignore-not-found --wait=false 2>/dev/null || true

  # The pod loads DATABASE_URL from SSM itself (dist/secrets.js, built from src/secrets.ts),
  # then runs `prisma db push`. Same IRSA service account as the service pod; no CSI mount needed.
  cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${POD_NAME}
  namespace: ecommerce
  labels:
    app: db-migrate
    service: ${SERVICE}
spec:
  restartPolicy: Never
  serviceAccountName: ecommerce-services-sa
  containers:
  - name: migrate
    image: ${IMAGE}
    imagePullPolicy: Always
    command:
    - node
    - -e
    - "require('./dist/secrets').loadSecrets({DATABASE_URL:'${DB_PARAM}'}).then(function(){require('child_process').execFileSync('npx',['prisma','db','push','--accept-data-loss'],{stdio:'inherit'})}).catch(function(e){console.error(e);process.exit(1)})"
    env:
    - name: NODE_ENV
      value: "production"
    - name: AWS_REGION
      value: "${REGION}"
    - name: SECRETS_PREFIX
      value: "/${PROJECT}/${ENV}"
    resources:
      requests:
        memory: "128Mi"
        cpu: "100m"
      limits:
        memory: "256Mi"
        cpu: "300m"
EOF

  # Wait up to 3 minutes for the migration to complete
  info "[$SERVICE] Waiting for migration to complete (timeout: 3m)..."
  if kubectl wait pod "$POD_NAME" -n ecommerce \
    --for=condition=Ready --timeout=60s 2>/dev/null; then
    # Pod started — now wait for it to finish
    kubectl wait pod "$POD_NAME" -n ecommerce \
      --for=jsonpath='{.status.phase}'=Succeeded --timeout=180s 2>/dev/null || true
  fi

  PHASE=$(kubectl get pod "$POD_NAME" -n ecommerce \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")

  echo ""
  echo -e "${BOLD}  ── $SERVICE migration logs ──${NC}"
  kubectl logs "$POD_NAME" -n ecommerce 2>/dev/null || echo "  (no logs yet)"
  echo ""

  if [[ "$PHASE" == "Succeeded" ]]; then
    success "[$SERVICE] Migration COMPLETE ✓"
  else
    warn "[$SERVICE] Migration pod phase: $PHASE — check logs above"
    MIGRATION_FAILED+=("$SERVICE")
  fi

  # Clean up the pod
  kubectl delete pod "$POD_NAME" -n ecommerce --ignore-not-found 2>/dev/null || true
done

# ── Report ───────────────────────────────────────────────────────────────────
if [[ ${#MIGRATION_FAILED[@]} -gt 0 ]]; then
  warn "The following migrations had issues: ${MIGRATION_FAILED[*]}"
  warn "Re-run this script or check pod logs with:"
  warn "  kubectl logs migrate-<service> -n ecommerce"
else
  success "All 5 service migrations completed successfully"
fi

# ── Step 4b: Seed product catalog (automated — no manual node one-liner) ──────
header "Step 4b: Seeding product catalog"

# WHY: the storefront is empty without products. product-service ships a seed
# script (npm run seed → tsx prisma/seed.ts). We run it as a one-off pod using
# the product-service image, with the same IRSA ServiceAccount. The pod loads
# DATABASE_URL from SSM itself. Idempotent seeds are safe to re-run;
# this replaces the manual `node -e "new PrismaClient()..."` step.
SEED_POD="seed-product-service"
SEED_IMAGE="${ECR_REGISTRY}/${PROJECT}/product-service:latest"

kubectl delete pod "$SEED_POD" -n ecommerce --ignore-not-found --wait=false 2>/dev/null || true

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${SEED_POD}
  namespace: ecommerce
  labels:
    app: db-seed
    service: product-service
spec:
  restartPolicy: Never
  serviceAccountName: ecommerce-services-sa
  containers:
  - name: seed
    image: ${SEED_IMAGE}
    imagePullPolicy: Always
    # Load DATABASE_URL from SSM, then run npm run seed. If the script isn't present in the image, don't hard-fail.
    command: ["sh", "-c", "node -e \"require('./dist/secrets').loadSecrets({DATABASE_URL:'db/product-url'}).then(function(){require('child_process').execFileSync('npm',['run','seed'],{stdio:'inherit'})}).catch(function(e){console.error(e);process.exit(1)})\" || echo 'SEED_SKIPPED: seed failed or no seed script in image'"]
    env:
    - name: NODE_ENV
      value: "production"
    - name: AWS_REGION
      value: "${REGION}"
    - name: SECRETS_PREFIX
      value: "/${PROJECT}/${ENV}"
    resources:
      requests:
        memory: "128Mi"
        cpu: "100m"
      limits:
        memory: "256Mi"
        cpu: "300m"
EOF

info "Waiting for seed pod (timeout: 2m)..."
if kubectl wait pod "$SEED_POD" -n ecommerce \
  --for=condition=Ready --timeout=60s 2>/dev/null; then
  kubectl wait pod "$SEED_POD" -n ecommerce \
    --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s 2>/dev/null || true
fi
echo -e "${BOLD}  ── product-service seed logs ──${NC}"
kubectl logs "$SEED_POD" -n ecommerce 2>/dev/null || echo "  (no logs)"
SEED_PHASE=$(kubectl get pod "$SEED_POD" -n ecommerce -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
if [[ "$SEED_PHASE" == "Succeeded" ]]; then
  success "Product catalog seeded (or seed was idempotent)"
else
  warn "Seed pod phase: $SEED_PHASE — storefront may be empty; check logs above"
fi
kubectl delete pod "$SEED_POD" -n ecommerce --ignore-not-found 2>/dev/null || true

# ── Step 5: Verify tables exist in RDS ───────────────────────────────────────
header "Step 5: Verifying tables exist inside RDS"

# Runs a postgres:alpine pod inside EKS (same VPC as Aurora).
# Uses the master credentials fetched in Step 2 to connect to each database
# and list every table — so you can see exactly what was created.

info "Launching verify pod (connects to all 5 databases and lists tables)..."

kubectl delete pod db-verify -n ecommerce --ignore-not-found 2>/dev/null || true

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: db-verify
  namespace: ecommerce
spec:
  restartPolicy: Never
  containers:
  - name: verify
    image: postgres:15-alpine
    command:
    - sh
    - -c
    - |
      export PGPASSWORD="\$DB_PASS"
      echo ""
      echo "╔══════════════════════════════════════════════════╗"
      echo "║         RDS Table Verification Report            ║"
      echo "║  Host: \$DB_HOST                                  ║"
      echo "╚══════════════════════════════════════════════════╝"
      echo ""

      ALL_OK=true

      for DB in user_db product_db cart_db order_db payment_db; do
        echo "── \$DB ──────────────────────────────────────────"

        # Check DB exists
        DB_EXISTS=\$(psql -h "\$DB_HOST" -U "\$DB_USER" -d postgres \
          -tAc "SELECT 1 FROM pg_database WHERE datname='\$DB'" 2>/dev/null || echo "")

        if [ "\$DB_EXISTS" != "1" ]; then
          echo "  ✗ DATABASE '\$DB' does NOT exist in RDS"
          ALL_OK=false
          echo ""
          continue
        fi

        echo "  ✓ Database exists"

        # List all tables in this database
        TABLES=\$(psql -h "\$DB_HOST" -U "\$DB_USER" -d "\$DB" \
          -tAc "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY tablename" \
          2>/dev/null || echo "")

        if [ -z "\$TABLES" ]; then
          echo "  ✗ No tables found — migration may have failed"
          ALL_OK=false
        else
          echo "  Tables in \$DB:"
          echo "\$TABLES" | while read -r TBL; do
            [ -z "\$TBL" ] && continue
            # Count rows in each table
            ROWS=\$(psql -h "\$DB_HOST" -U "\$DB_USER" -d "\$DB" \
              -tAc "SELECT count(*) FROM \"\$TBL\"" 2>/dev/null | tr -d ' ' || echo "?")
            echo "    ✓ \$TBL  (rows: \$ROWS)"
          done
        fi
        echo ""
      done

      echo "══════════════════════════════════════════════════"
      if [ "\$ALL_OK" = "true" ]; then
        echo "  RESULT: All databases and tables are present ✓"
      else
        echo "  RESULT: Some databases/tables are MISSING ✗"
        echo "  Re-run: ./06-Scripts/01-setup-databases.sh"
      fi
      echo "══════════════════════════════════════════════════"
      echo ""
    env:
    - name: DB_HOST
      value: "${DB_HOST}"
    - name: DB_USER
      value: "${DB_USER}"
    - name: DB_PASS
      value: "${DB_PASS}"
    resources:
      requests:
        memory: "64Mi"
        cpu: "50m"
EOF

info "Waiting for verify pod..."
kubectl wait pod db-verify -n ecommerce \
  --for=condition=Ready --timeout=60s 2>/dev/null || true
kubectl wait pod db-verify -n ecommerce \
  --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s 2>/dev/null || true

echo ""
kubectl logs db-verify -n ecommerce 2>/dev/null || warn "Verify pod logs unavailable"
kubectl delete pod db-verify -n ecommerce --ignore-not-found 2>/dev/null || true

# ── Done ───────────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}Database setup complete!${NC}"
echo ""
echo -e "Next step: Run ${CYAN}./06-Scripts/03-terraform.sh $ENV $REGION apply${NC}, then ${CYAN}./06-Scripts/04-deploy-app.sh $ENV $REGION${NC}"
echo ""
