# Disaster Recovery Runbook

**Project:** pip-project-ecommerce  
**Primary Region:** us-east-1 (N. Virginia)  
**DR Region:** us-west-2 (Oregon)  
**Target RTO:** ~2 minutes to bring the DR endpoint up (TARGET, the drill must confirm)  
**Target RPO:** 0 for a planned switchover; an unplanned failover can lose recent writes (TARGET, the drill must confirm)  
**Last Updated:** 2026

---

## Before You Start — Read This First

This document tells you exactly what to do, step by step, if the primary AWS region (us-east-1) fails.

**Think of it like this:**
- Your production app runs in us-east-1 (your main office)
- us-west-2 has a warm standby (your backup office)
- When the main office has a fire, you move operations to the backup office
- This document is the fire drill — follow it exactly, do not skip steps

**Who runs this:** The on-call engineer. You can do this alone — no extra help needed.

**Tools you need on your laptop before starting:**
- AWS CLI configured (`aws configure`)
- kubectl, terraform and the other CLI tools (`06-Scripts/01-prerequisites.sh` installs them)
- git access to this repo

Run every DR action with the scripts in `06-Scripts/`, from the repo root. The manual `aws` and `kubectl` commands in this document are for checking status.

**Time estimate per phase:**
```
Phase 1 — Confirm failure:     5 minutes
Phase 2 — Find the DR endpoint:   2 minutes
Phase 3 — Promote database:       3 minutes
Phase 4 — Build DR stack (if needed): 25-35 minutes
Phase 5 — Deploy application:     10 minutes
Phase 6 — Verify everything:      10 minutes
Phase 7 — Notify stakeholders:    5 minutes
─────────────────────────────────────────
Total:                            ~60 minutes (estimate; the drill must confirm)
DR endpoint available:            after Phase 5 (no automatic DNS reroute)
```

---

## Current Architecture — Normal Operation

```
User's Browser
      │ HTTP(S) to the ALB DNS hostname (no custom domain yet)
      ▼
AWS WAF  (blocks attacks)
      │
      ▼
Public frontend ALB  [us-east-1, Gateway API: 03-Kubernetes/frontend/gateway.yaml]
      │
      ▼
EKS Pods  [us-east-1, private subnets]
  frontend + 6 backend services
  (internal backend ALB: 03-Kubernetes/services/gateway-internal.yaml)
  (admin ALB, Cognito-protected: ArgoCD, Grafana, Prometheus, Kibana)
      │
      ▼
RDS Proxy → Aurora PostgreSQL  [us-east-1, database subnets]
  pip-project-ecommerce-cluster (writer + 2 readers)
      │ replicates continuously
      ▼
Aurora Global DB  [us-west-2, STANDBY — read-only]
  pip-project-ecommerce-cluster-dr
```

**What is ready in us-west-2 RIGHT NOW:**
- ✅ Aurora secondary cluster running (read-only replica; check the lag in Step 3.1)
- ❓ EKS DR cluster and worker nodes — check with `05-dr-failover.sh status`. The DR scripts scale the node group up.
- ✅ WAF for us-west-2 is built by the DR stack (module `waf_dr`)
- ❌ No custom domain and no Route 53 failover. Users reach the app through ALB hostnames.
- ❌ ECR images in us-west-2 — ECR is not replicated, so the DR deploy builds and pushes them

---

## PHASE 1 — Confirm the Failure (5 minutes)

Do not skip this. Many "outages" are monitoring glitches, not real failures.

### Step 1.1 — Check the AWS Service Health Dashboard

Open this URL in your browser:
```
https://health.aws.amazon.com/health/status
```

Look for: **us-east-1** listed as degraded or unavailable.

Also check the AWS status page:
```
https://status.aws.amazon.com/
```

If neither shows an issue → **the problem may be in your application, not AWS**. Go to the incident-response runbook instead.

### Step 1.2 — Try to reach your application yourself

```bash
# Get the primary frontend ALB hostname from the Gateway status
# (if the cluster is reachable), or from the EC2 Load Balancers console
kubectl get gateway -n ecommerce

# Try the website
curl -I http://<PRIMARY_ALB_HOSTNAME>

# Try the user health endpoint directly
curl -I http://<PRIMARY_ALB_HOSTNAME>/api/users/health

# Check what DNS is returning for the ALB hostname
nslookup <PRIMARY_ALB_HOSTNAME>
```

**If the website is unreachable AND AWS confirms us-east-1 is down → proceed to Phase 2.**

### Step 1.3 — Check the DR status

```bash
./06-Scripts/05-dr-failover.sh status
```

This shows which region is the Aurora global writer, the DR cluster and node group state, and the DR ALB hostname if one exists. Nothing reroutes automatically: this platform has no Route 53 failover. Run `outage` (Phase 3) only after AWS confirms us-east-1 is down.

---

## PHASE 2 — Find the DR Endpoint (no DNS reroute)

### There is no automatic DNS failover

The platform has no custom domain yet (`domain_name` is empty), so Route 53 and ACM are not created and nothing moves users automatically. Users reach the app through ALB DNS hostnames. The DR endpoint is the DR frontend ALB hostname that `05-dr-failover.sh` prints.

### Step 2.1 — Get the DR endpoint

```bash
./06-Scripts/05-dr-failover.sh status
```

If the output includes a DR frontend hostname, the DR app is up. If it does not, the DR app is not deployed yet: continue with Phases 3 to 5.

### Step 2.2 — Tell users where to go

Do not give users the DR hostname until Phase 6 passes. Phase 7 covers what to tell stakeholders.

---

## PHASE 3 — Promote Aurora Database (3 minutes)

> **This is the most critical step.** The database is the source of truth for all orders, users, products, and payments. We must promote the DR replica to a writer BEFORE the EKS cluster connects to it.

### Why promotion is needed

The Aurora DR cluster in us-west-2 is a read-only secondary. It receives writes from the us-east-1 primary via replication. Promoting it makes it the writer, so it accepts reads and writes. The DR scripts handle this:

```
Before promotion:
  us-east-1 Aurora Writer ──replicates──► us-west-2 Aurora (read-only)

After outage (unplanned) or drill (planned switchover):
  us-west-2 Aurora ──is the global writer─► accepts reads + writes
```

### Step 3.1 — Check current replication lag

```bash
# Check how far behind the DR cluster is
aws cloudwatch get-metric-statistics \
  --namespace AWS/RDS \
  --metric-name AuroraGlobalDBReplicationLag \
  --dimensions Name=DBClusterIdentifier,Value=pip-project-ecommerce-cluster-dr \
  --start-time $(date -u -d '5 minutes ago' +%Y-%m-%dT%H:%M:%SZ) \
  --end-time $(date -u +%Y-%m-%dT%H:%M:%SZ) \
  --period 60 \
  --statistics Average \
  --region us-west-2

# Result is in milliseconds. Use this value as an estimate of the RPO
# for an unplanned failover. A planned switchover (drill) loses no data.
```

Write down the replication lag here: **_______ ms** (this is your RPO for this incident)

### Step 3.2 — Run the outage action (unplanned failover)

Use this only for a real us-east-1 outage. For a test, use `05-dr-failover.sh drill` instead (see the DR test schedule).

```bash
./06-Scripts/05-dr-failover.sh outage
```

The script asks you to type `outage` to confirm. It runs `failover-global-cluster --allow-data-loss` against the Aurora global cluster in us-west-2, so the DR cluster becomes the writer. Because this is unplanned, **data written in us-east-1 but not yet replicated may be lost.** Record the RPO you measure here: **_______**

The script then scales the DR node group and deploys the app to us-west-2 (see Phase 5 for what it does).

### Step 3.3 — Check the promotion

```bash
./06-Scripts/05-dr-failover.sh status
```

Confirm that the Aurora global cluster writer is in us-west-2 before you continue.

### Step 3.4 — Get the new writer endpoint

```bash
# Get the writer endpoint for the promoted DR cluster
aws rds describe-db-clusters \
  --db-cluster-identifier pip-project-ecommerce-cluster-dr \
  --region us-west-2 \
  --query 'DBClusters[0].Endpoint' \
  --output text
```

Write this down: **DB writer endpoint: _______________________________**

### Step 3.5 — Confirm the app's database settings

The app does not use Kubernetes Secrets. Services read the database settings directly at runtime through IRSA:

- **Secrets Manager:** `pip-project-ecommerce-db-credentials` (DB username and password)
- **SSM Parameter Store:** `DATABASE_URL` SecureStrings at `/pip-project-ecommerce/${ENV}/db/<service>-url`

Check that the `DATABASE_URL` parameters in us-west-2 point at the writer endpoint from Step 3.4. Do not edit the secret by hand. If they do not, fix them with the DR scripts and confirm before continuing.

```bash
aws ssm get-parameter \
  --name /pip-project-ecommerce/prod/db/user-service-url \
  --with-decryption \
  --region us-west-2 \
  --query Parameter.Value \
  --output text
```

---

## PHASE 4 — Provision EKS Cluster in DR Region (25-35 minutes)

The EKS cluster in us-west-2 is built by the Terraform wrapper. For the drill and outage paths, `05-dr-failover.sh` scales the DR node group; the cluster itself must already exist, so build it here if `status` shows it is missing.

> ☕ **This phase takes 25-35 minutes.** Users may see errors until Phase 5 completes. That is expected.

### Step 4.1 — Set environment variables

The wrapper stops if these are unset, so export them first. Take the values from your password manager, not from git:

```bash
export AWS_DEFAULT_REGION=us-west-2

export TF_VAR_db_master_password="<your Aurora master password>"
export TF_VAR_jwt_secret="<your JWT secret>"
export TF_VAR_internal_service_key="<your internal service key>"
export TF_VAR_redis_auth_token="<your Redis auth token>"
```

### Step 4.2 — Build the DR stack with the Terraform wrapper

```bash
./06-Scripts/03-terraform.sh prod us-west-2 apply
```

Use `FRESH=1` only if a previous destroy left CloudWatch log groups or logs buckets behind. It deletes them before apply:

```bash
FRESH=1 ./06-Scripts/03-terraform.sh prod us-west-2 apply
```

The wrapper applies in phases: the EKS cluster and networking first, then the EKS add-ons once Helm can connect. Expect the full apply to take about 25-35 minutes. Terraform creates the us-west-2 VPC, EKS cluster, ElastiCache, WAF (`waf_dr`) and the rest of the stack. It does not recreate the Aurora global cluster.

### Step 4.3 — Confirm the cluster

```bash
aws eks update-kubeconfig \
  --name pip-project-ecommerce-cluster \
  --region us-west-2

kubectl cluster-info
kubectl get nodes
```

Nodes should be Ready. The scripts scale the node group to `DR_NODEGROUP_SIZE` (default 3) when you run `drill` or `outage`.

---

## PHASE 5 — Deploy Application to DR Cluster (10 minutes)

The EKS cluster is running but empty. The deploy script builds and pushes images to the us-west-2 ECR (ECR is not replicated across regions), applies the manifests, and waits for the Gateways.

### Step 5.1 — Run the DR action (drill or outage)

For an outage, run `outage` (Phase 3). For a drill, run `drill`. Both call the same deploy step, which:

1. Scales the `pip-project-ecommerce-workers` node group to `DR_NODEGROUP_SIZE`.
2. Runs `./06-Scripts/04-deploy-app.sh prod us-west-2 latest apply`.
3. Prints the DR frontend hostname as `http://<gateway-address>`.

If you need to redeploy the app by hand, run the deploy script directly:

```bash
./06-Scripts/04-deploy-app.sh prod us-west-2 latest apply
```

### Step 5.2 — Get the DR ALB hostname

The DR endpoint is the DR frontend ALB hostname. It is printed at the end of the drill and is also on the frontend Gateway:

```bash
kubectl get gateway -n ecommerce
```

Write down the DR ALB hostname: **_________________________________**

There is no Route 53 record to update. Users reach the app through this hostname.

---

## PHASE 6 — Verify Everything is Working (10 minutes)

Do every check. Do not skip any.

### Step 6.1 — Database check

```bash
# Confirm the DR Aurora cluster is the writer
aws rds describe-db-clusters \
  --db-cluster-identifier pip-project-ecommerce-cluster-dr \
  --region us-west-2 \
  --query 'DBClusters[0].{Status:Status,Writer:DBClusterMembers[0].IsClusterWriter}' \
  --output table

# Expected: Status=available, IsClusterWriter=true
```

### Step 6.2 — EKS nodes check

```bash
# All nodes should be Ready
kubectl get nodes

# Expected: Ready nodes (the drill and outage actions scale the node group to DR_NODEGROUP_SIZE, default 3)
```

### Step 6.3 — Pods and Gateways check

```bash
# All pods should be Running
kubectl get pods -n ecommerce

# Gateways should have an ADDRESS (the ALB hostname)
kubectl get gateway -n ecommerce

# If any pod is in Error or CrashLoopBackOff:
kubectl logs <pod-name> -n ecommerce --tail=30
# Most likely cause: DATABASE_URL in SSM still points at the old writer, or a missing IRSA permission
```

### Step 6.4 — Health endpoint checks

```bash
# Check each service health
for port in 4001 4002 4003 4004 4005 4006; do
  POD=$(kubectl get pods -n ecommerce -o name | head -1)
  echo -n "Port $port: "
  kubectl exec -n ecommerce $POD -- \
    curl -sf http://localhost:$port/health 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])" 2>/dev/null || echo "FAILED"
done
```

### Step 6.5 — Full smoke test from outside

```bash
DR_HOST="<DR ALB hostname from Step 5.2>"

# Test the website responds
curl -I http://${DR_HOST}
# Expected: HTTP/1.1 200 OK

# Test the user health endpoint
curl -s http://${DR_HOST}/api/users/health | python3 -m json.tool
# Expected: {"service": "user-service", "status": "ok"}

# Test product listing (read from DB)
curl -s http://${DR_HOST}/api/products | python3 -m json.tool
# Expected: {"products": [...]}
```

### Step 6.6 — ALB health check

```bash
# Check all target groups have healthy targets
aws elbv2 describe-target-health \
  --target-group-arn $(aws elbv2 describe-target-groups \
    --region us-west-2 \
    --query 'TargetGroups[0].TargetGroupArn' \
    --output text) \
  --region us-west-2 \
  --query 'TargetHealthDescriptions[*].{Target:Target.Id,Health:TargetHealth.State}' \
  --output table

# Expected: all targets showing "healthy"
```

### Step 6.7 — End-to-end user journey test

```bash
# 1. Register a test user
curl -X POST http://${DR_HOST}/api/users/register \
  -H "Content-Type: application/json" \
  -d '{"name":"DR Test","email":"drtest@test.com","phone":"9999999999","password":"DrTest123!"}'

# Expected: {"user":{"id":"...","name":"DR Test",...}}

# 2. Login
curl -X POST http://${DR_HOST}/api/users/login \
  -H "Content-Type: application/json" \
  -d '{"email":"drtest@test.com","phone":"9999999999","password":"DrTest123!"}'

# Expected: {"token":"eyJ...","user":{...}}
# Copy the token

# 3. List products (confirms DB reads work)
curl http://${DR_HOST}/api/products
# Expected: {"products":[...]}
```

If all three work → **DR is fully operational.** 🎉

---

## PHASE 7 — Notify Stakeholders (5 minutes)

### Step 7.1 — Post to Slack #incidents

```
🚨 INCIDENT UPDATE — DR FAILOVER COMPLETE

Time:       [current time UTC]
Status:     ✅ Service RESTORED
Affected:   [describe what users saw, e.g. "Website unavailable for X minutes"]
Root cause: us-east-1 regional issue — [brief description]
Resolution: Failed over to us-west-2 DR region
Data loss:  [measured RPO from Step 3.2, or "none" for a planned switchover]

Users can now access the app at [DR ALB hostname].
We are monitoring the DR environment closely.
Post-mortem will be published within 24 hours.
```

The sns-to-slack Lambda can post alerts to Slack once its webhook is set after deploy (see `07-Lambda/deploy.sh`).

### Step 7.2 — Create incident ticket

Open a ticket in your project management tool with:
- Incident start time
- Detection time (how long before anyone noticed)
- Recovery time
- Impact (how many users, which features)
- Replication lag at failover time

---

## PHASE 8 — After Primary Region Recovers (Optional)

Once us-east-1 is healthy again, you can fail back.

> **Do not rush this.** The DR environment in us-west-2 is fully functional. Run it for at least 24 hours after primary recovery before failing back.

### Step 8.1 — Fail back to us-east-1

```bash
./06-Scripts/05-dr-failover.sh failback
```

The script asks you to type `failback` to confirm. It runs a planned switchover of the Aurora global cluster back to us-east-1 (no data loss) and redeploys the app there. Check the result:

```bash
./06-Scripts/05-dr-failover.sh status
```

Rebuild the us-east-1 stack first with `./06-Scripts/03-terraform.sh prod us-east-1 apply` if its EKS cluster is missing.

### Step 8.2 — Destroy DR environment (cost saving)

Only do this after failback is confirmed.

```bash
# 1. Remove the app from the DR cluster (deletes pods and Gateways first)
./06-Scripts/04-deploy-app.sh prod us-west-2 latest destroy

# 2. Destroy the us-west-2 infrastructure (optional: SNAPSHOT=1 takes EBS snapshots first)
SNAPSHOT=1 ./06-Scripts/03-terraform.sh prod us-west-2 destroy
```

The app must be destroyed before Terraform. Otherwise the Gateway load balancers leave ENIs behind and the VPC teardown hangs.

---

## Quick Reference Card

Print this and keep it at your desk.

```
┌─────────────────────────────────────────────────────────────┐
│           DR QUICK REFERENCE — pip-project-ecommerce        │
├─────────────────────────────────────────────────────────────┤
│ PRIMARY:  us-east-1  │  DR:  us-west-2                      │
├─────────────────────────────────────────────────────────────┤
│ Aurora primary:  pip-project-ecommerce-cluster (us-east-1)  │
│ Aurora DR:       pip-project-ecommerce-cluster-dr (us-west-2)│
│ Global DB:       pip-project-ecommerce-global-db             │
│ EKS cluster:     pip-project-ecommerce-cluster               │
├─────────────────────────────────────────────────────────────┤
│ STATUS:    ./06-Scripts/05-dr-failover.sh status            │
│                                                             │
│ TEST:      ./06-Scripts/05-dr-failover.sh drill             │
│   Planned switchover to us-west-2, no outage, no data loss  │
│                                                             │
│ OUTAGE:    ./06-Scripts/05-dr-failover.sh outage            │
│   Unplanned failover (real us-east-1 outage only)           │
│   Can lose data; RPO may be > 0                             │
│                                                             │
│ FAILBACK:  ./06-Scripts/05-dr-failover.sh failback          │
│   Planned switchover back to us-east-1                      │
│                                                             │
│ BUILD DR:  ./06-Scripts/03-terraform.sh prod us-west-2 apply│
│ DEPLOY:    ./06-Scripts/04-deploy-app.sh prod us-west-2 latest apply │
├─────────────────────────────────────────────────────────────┤
│ VERIFY:    curl -I http://<DR_ALB_HOSTNAME> → 200 OK        │
│            curl .../api/users/health → {"status":"ok"}      │
│            Register + login test user                       │
├─────────────────────────────────────────────────────────────┤
│ CONTACTS                                                     │
│   On-call lead:  ___________________________                 │
│   AWS TAM:       ___________________________                 │
│   Slack:         #incidents                                  │
└─────────────────────────────────────────────────────────────┘
```

---

## Common Problems and Fixes

| Problem | Symptom | Fix |
|---------|---------|-----|
| Pods stuck in Pending | `kubectl get pods` shows Pending | Nodes not ready yet — wait 5 more minutes for EKS node group |
| Pods in CrashLoopBackOff | `kubectl logs <pod>` shows DB connection error | `DATABASE_URL` in SSM does not point at the DR writer — check Step 3.5 and fix the parameter |
| ALB health check failing | `aws elbv2 describe-target-health` shows unhealthy | Pods not ready — check pod status with `kubectl get pods -n ecommerce` |
| Gateway has no ADDRESS | `kubectl get gateway -n ecommerce` shows no hostname | The AWS Load Balancer Controller may still be provisioning the ALB — wait a few minutes, then check controller logs |
| Redis connection refused | Cart/payment pods crashing | ElastiCache not ready yet — wait 5 minutes then restart pods |
| Terraform apply fails | Provider error or region mismatch | Check the `03-terraform.sh` arguments (`prod us-west-2 apply`), then run `terraform init -reconfigure` if needed |
| Destroy hangs on VPC/ENIs | `03-terraform.sh destroy` stalls on subnets or security groups | Run `04-deploy-app.sh ... destroy` first so the ALB Gateways are removed, then retry |
| Old CloudWatch log groups block apply | Apply fails with "already exists" on log groups | Re-run with `FRESH=1` (Terraform destroy does not delete log groups) |
| Aurora promotion stuck | Status stays "promoting" for > 5 minutes | Check AWS RDS console in us-west-2 for error events |
| No DB password available | Secrets Manager not reachable | Check AWS Secrets Manager in us-east-1 (if accessible) or use your secure notes |

---

## DR Test Schedule

Run a DR test every 6 months to make sure this runbook still works.

| Test | Frequency | What to test |
|------|-----------|-------------|
| Drill (planned switchover) | Every 6 months | Run `05-dr-failover.sh drill`, then `failback` |
| Aurora promotion test | Every 6 months | Included in the drill: confirm the writer moved with `status` |
| Full DR drill | Annually | Follow all phases in a separate test environment |
| Backup restore test | Quarterly | Restore Aurora snapshot to verify backup integrity |


---

*Document version: 1.0 | Project: pip-project-ecommerce*  
*Keep this document updated whenever infrastructure changes.*  
*Print the Quick Reference Card and keep it accessible offline.*
