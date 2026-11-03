# Architecture Deep Dive — pip-project-ecommerce

A complete architectural explanation of the platform: why each component exists,
what problem it solves, and how the pieces fit together. Written for interview
prep and onboarding. Where something is a design (not yet built in this repo),
it is labelled **[DESIGN]**.

Account: `497149484677` · Primary: `us-east-1` · DR: `us-west-2` · Entry point: ALB DNS hostnames (no custom domain yet)

![Architecture diagram](diagrams/architecture-diagram.jpeg)
---

## 1. The big picture

A multi-region e-commerce platform on AWS EKS, provisioned with Terraform, deployed
with a GitOps flow (ArgoCD), with three Application Load Balancers and an
Aurora Global Database for cross-region disaster recovery. No custom domain is
configured yet, so users reach the app through ALB DNS hostnames over HTTP.

```
                         Internet
                            │
              Public frontend ALB (ALB DNS hostname)
              Gateway API: 03-Kubernetes/frontend/gateway.yaml
                            │
            ┌───────────────┴────────────────┐
       us-east-1 (PRIMARY)              us-west-2 (DR, warm standby)
            │                                  │
     Frontend pods (Next.js)          Frontend pods
            │                                  │
   Internal backend ALB  ── /api/* ──►  Internal backend ALB
   (03-Kubernetes/services/             (same services)
    gateway-internal.yaml)
   user / product / cart /
   order / payment / notification
            │                                  │
   Aurora PostgreSQL (writer)  ──►  Aurora secondary (read-only)
   ElastiCache Redis                 (Aurora Global Database replication)

   Admin ALB (Cognito-protected, 03-Kubernetes/admin/)
   → ArgoCD, Grafana, Prometheus, Kibana
```

Request flow for a page: Internet → public frontend ALB → frontend (Next.js) pod →
the frontend's server-side route (`app/api/region/route.ts`, `lib/api.ts`) calls
the internal backend ALB → the matching backend service → Aurora / Redis.

---

## 2. Why the tokens exist — JWT, Redis AUTH, internal service key

The platform uses **three different secrets for three different trust problems.**
They are not interchangeable.

### 2.1 JWT secret — *proves who the end user is*
- **Problem it solves:** HTTP is stateless. After a user logs in, every later
  request ("show my cart", "place my order") must prove it's the same
  authenticated user — without the server storing a session for each one.
- **How:** on successful login, user-service signs a JSON Web Token with the
  shared `JWT_SECRET` (`jwt.sign({sub:userId,email}, secret, {expiresIn:'1h'})`).
  The browser sends it as `Authorization: Bearer <token>` on later calls. Each
  service verifies the signature with the **same** secret (`jwt.verify`). A valid
  signature = the token was issued by us and hasn't been tampered with.
- **Why one shared secret across services:** any service (cart, order, payment)
  must independently validate a token issued by user-service. They all share
  `JWT_SECRET` so verification works anywhere without calling back to
  user-service. (Seen in `user-service/src/index.ts`: `secret=process.env.JWT_SECRET`.)
- **Why it must match across regions:** after a DR failover, tokens issued in
  us-east-1 must still validate in us-west-2 — so the DR region must use the
  **same** JWT value.

### 2.2 Internal service key — *proves one service is calling another*
- **Problem it solves:** some endpoints are internal-only (e.g.
  `GET /internal/users/:id`), meant to be called service-to-service, never by a
  browser. A JWT proves a *user*; it does not prove a *service*.
- **How:** internal endpoints require the header `x-internal-key` to equal
  `INTERNAL_SERVICE_KEY`. (In code: `if(req.headers['x-internal-key']!==internalKey)
  return res.status(403)`.) A browser never has this key, so it cannot reach
  internal routes even with a valid user JWT.
- **Why separate from JWT:** different trust boundary. JWT = user identity (public
  edge). Internal key = service identity (private mesh). Mixing them would let a
  logged-in user hit internal admin paths.

### 2.3 Redis AUTH token — *proves the service may use the cache*
- **Problem it solves:** ElastiCache Redis is a shared in-memory store. Without
  auth, anything that reaches it on the network can read/write sessions and carts.
- **How:** Redis is configured with an AUTH token; services present it to connect.
  The token is created by the `modules/elasticache` module and stored in Secrets
  Manager. Cart and payment pods read it directly from AWS with their IRSA-bound
  ServiceAccount (no Kubernetes Secret or CSI mount).
- **Why Secrets Manager (not SSM) for this one:** it's a standalone raw secret
  value, and Secrets Manager supports rotation. The DB URLs and JWT secret are
  stored in **SSM SecureString** instead (see §6).

**Summary table**

| Secret | Proves | Where stored | Who uses it |
|---|---|---|---|
| JWT secret | the end user's identity | SSM SecureString | all services (verify) |
| Internal service key | a service's identity | SSM SecureString | internal `/internal/*` routes |
| Redis AUTH token | right to use the cache | Secrets Manager | cart, payment |

---

## 3. Why Redis (ElastiCache) — what problem it solves

Redis is **not a database**; it's an ephemeral cache that removes load from Aurora
and makes correctness possible across multiple pod replicas. Four concrete jobs
(documented in `modules/elasticache/main.tf`):

1. **Session / token blacklist (user-service).** JWTs are stateless — you can't
   "cancel" one. On logout, the token's ID is stored in Redis with a TTL matching
   the token expiry, so a logged-out token is rejected. Zero DB hits per auth check.
2. **Cart caching (cart-service).** The cart is read on every page view. Keeping
   the active cart in Redis (TTL ~24h) means the most frequent operation never
   touches Aurora. The cart is written to Aurora only at checkout. This is the
   standard high-traffic e-commerce pattern.
3. **Rate-limit counters.** Redis atomic `INCR`+`EXPIRE` gives per-IP/per-user
   counters that are correct across all pod replicas — impossible with in-process
   memory counters (each pod would count separately).
4. **Idempotency keys (payment-service).** Payment retries must not double-charge.
   Redis stores payment idempotency keys (short TTL) as a dedup store — far
   cheaper and faster than a DB unique-constraint check.

**Placement:** Redis lives in **private subnets** (same tier as EKS workers), not
database subnets, because it is cache, not a system of record. Aurora lives in the
database subnets.

---

## 4. DNS: why CNAME vs A-record, and why an ALIAS A-record

> **Status:** no domain is configured yet. The `route53-acm` module is gated by
> `domain_name != ""`, so no hosted-zone records are created today. Users reach
> the app through the ALB DNS hostnames. This section explains the design that
> applies once a domain is added.

### The constraint
- An **A record** maps a name → IP address(es).
- A **CNAME** maps a name → another name.
- **Rule:** you cannot put a CNAME at the zone apex (the bare `pip-ecommerce.com`).
  DNS forbids a CNAME coexisting with the SOA/NS records that must exist at the apex.

### The problem
An ALB has **no fixed IP** — AWS changes its IPs freely. So you can't hardcode an
A record with an IP, and you can't CNAME the apex to the ALB's DNS name.

### The solution (when a domain is added) — Route53 **ALIAS A-record**
An alias A-record is an AWS-specific record that points at an AWS resource (the
ALB) by name but **answers like an A record** (returns the ALB's current IPs,
refreshed automatically). Once `domain_name` is set, the apex record in
`route53-acm/main.tf` would be an alias:
```hcl
alias {
  name    = <alb_dns_name>
  zone_id = <alb_zone_id>
  evaluate_target_health = true
}
```
- **Apex (`<domain>`)** → alias A-record (CNAME not allowed here).
- **`www.`** → also an alias A-record here (could be a CNAME, kept as alias for
  consistency + health evaluation).
- **Benefit:** when the ALB's IPs change (or the ALB is rebuilt), the alias
  auto-follows — no record edit needed, no TTL games.

---

## 5. Why ACM certificate is required (and the regional catch)

> **Status:** ACM certificates are gated by `domain_name` and are **not active**.
> The public frontend Gateway (`03-Kubernetes/frontend/gateway.yaml`) currently
> exposes only an HTTP:80 listener. The sections below describe what is needed
> once a domain and certificate exist.

- **Problem:** browsers require HTTPS; HTTPS needs a TLS certificate the browser
  trusts. A self-signed cert triggers warnings.
- **ACM** issues a free, auto-renewing, publicly-trusted certificate for the
  chosen domain. It's validated via DNS (a CNAME ACM asks you to add, which
  Route53 would add automatically in `route53-acm`).
- **Attachment (future):** the cert would be attached to an HTTPS listener on the
  frontend Gateway (443). The ALB terminates TLS; traffic inside the VPC (ALB→pods)
  is plain HTTP, which is normal.
- **Regional catch:** ACM certs for ALBs are **regional**. A REGIONAL ALB in
  us-west-2 needs a cert issued **in us-west-2**. The us-east-1 cert cannot be
  attached to the DR ALB.
- **CNAME/A vs cert:** the cert is tied to the **domain**, not the ALB. Changing
  the ALB does NOT require reissuing the cert — only re-pointing the Route53 alias.

---

## 6. How a pod gets database credentials — IRSA + direct AWS reads (the key scenario)

This is the most-asked "how does it actually work" question. **No secret is ever
baked into an image, a plain env var in git, or a Kubernetes Secret.** The
platform has no Kubernetes Secrets and no Secrets Store CSI driver. Services read
AWS directly. Here is the full chain.

### The actors
- **IRSA** (IAM Roles for Service Accounts): maps a Kubernetes ServiceAccount to
  an AWS IAM role via the cluster's OIDC provider.
- **AWS SSM Parameter Store**: holds the `DATABASE_URL` SecureStrings at
  `/${PROJECT}/${ENV}/db/${SVC}-url`, plus the JWT and internal service keys.
- **AWS Secrets Manager**: holds the database master credentials
  (`pip-project-ecommerce-db-credentials`) and the Redis AUTH token.
- **`03-Kubernetes/platform/`**: the ServiceAccount manifests that carry the IRSA
  annotation. These replace the former `secrets/` folder.

### Step-by-step: how `cart-service` gets its DB URL + Redis token
1. The pod runs under ServiceAccount **`ecommerce-services-sa`**, which is
   annotated with an IAM role ARN (`...-services-role`, or `-dr-services-role` in
   the DR region).
2. When the pod starts, EKS injects a short-lived **OIDC web-identity token**.
3. The service's AWS SDK exchanges that token with
   `sts:AssumeRoleWithWebIdentity` → gets temporary AWS creds for the services
   role. (If the role's trust policy doesn't trust this cluster's OIDC provider,
   you get `AccessDenied` — exactly the cross-region bug we hit.)
4. Using those creds, the service reads its own parameters at startup:
   - `/${PROJECT}/${ENV}/db/cart-url` (SSM SecureString) → `DATABASE_URL`
   - the JWT and internal service keys (SSM SecureStrings)
   - the Redis AUTH token (Secrets Manager)
5. The SecureString/secret values are **KMS-encrypted at rest**; the role also has
   `kms:Decrypt` (with a `kms:ViaService` condition for secretsmanager/ssm — and
   `sns` for the login-publish path). KMS decrypts on read.
6. Prisma connects to Aurora using the `DATABASE_URL` value read in step 4.

### Why this is secure
- No secret in the image, git, or a plain ConfigMap.
- Credentials to AWS are **short-lived** (STS), per-pod, and scoped by the IAM
  policy (only this project's SSM paths + secrets).
- At rest everything is KMS-encrypted; in transit to Aurora it's `sslmode=require`.

### Why DATABASE_URL uses the Aurora **writer** endpoint (not RDS Proxy)
RDS Proxy rejects Prisma's TLS handshake on Aurora PostgreSQL 17 (`P1001`). The
writer endpoint works reliably, so `modules/aurora/proxy.tf` builds the URL from
`aws_rds_cluster.primary.endpoint`. (The `#` in the password is URL-encoded as
`%23`, else Prisma misparses the port.)

---

## 7. IAM / RBAC / network security — layered defence

### 7.1 IAM (AWS-level identity)
- **Cluster/node roles** (`modules/iam`): let EKS manage the cluster and nodes.
- **IRSA roles** (`modules/iam-irsa`): per-workload least privilege.
  - `ecommerce-services-role` — backend pods: read this project's SSM + Secrets
    Manager, publish SNS, send SES, pull ECR, `kms:Decrypt`/`GenerateDataKey`
    via secretsmanager/ssm/**sns**. (The SNS entry is required because login
    publishes `USER_LOGIN_SUCCESS` to a KMS-encrypted SNS topic — missing it =
    login 500.)
  - `lb-controller-role` — the AWS Load Balancer Controller (manages ALBs).
  - `ebs-csi-role`, `cluster-autoscaler-role` — each scoped to its job.
- **DR note:** IRSA roles are **OIDC-bound per cluster**. Each EKS cluster has its
  own OIDC provider, so the DR cluster needs its own `-dr-services-role` whose
  trust policy trusts the us-west-2 OIDC issuer. Reusing the primary role in DR
  causes `AssumeRoleWithWebIdentity AccessDenied`.

### 7.2 Kubernetes RBAC (cluster-level identity)
- **ServiceAccount** `ecommerce-services-sa` is the identity all backend pods run
  as; it carries the IRSA annotation that bridges K8s identity → AWS identity.
- **RBAC governs what that SA (and human users via the aws-auth/EKS access entries)
  can do inside the cluster.** Admin tooling is reached through the Cognito-protected
  admin ALB, not public IPs.
- **Separation:** pod → AWS access is granted ONLY through the SA's IRSA role, not
  node credentials — so a compromised pod can't use the node's broader permissions.

### 7.3 Network security (VPC-level)
- **Subnet tiers:** public (ALBs, NAT), private (EKS nodes, Redis), database
  (Aurora). Pods and DB are never in public subnets.
- **Security groups** are the real firewall:
  - Aurora SG allows **5432 only from the EKS node SG** (the auto-created cluster
    SG) and the bastion. Nothing else can reach the DB. (Getting this source SG
    wrong = pods "Can't reach database server" even though the DB is healthy —
    a bug we hit after rearranging SGs.)
  - Redis SG allows **6379 only from EKS nodes**.
- **WAF:** the `modules/waf` web ACL provides managed rule groups and sends its
  logs to Firehose/S3.
- **TLS:** Aurora connections use `sslmode=require`. ALB HTTPS is not active yet
  because the ACM certificate is gated on `domain_name` (see §5).
- Different VPC CIDRs per region (10.1/16 primary, 10.2/16 DR) so they could peer
  without overlap.

---

## 8. The Gateway files — how traffic is designed

Ingress has been replaced by the Gateway API (`Gateway`, `HTTPRoute`,
`TargetGroupConfiguration`, `LoadBalancerConfiguration`). Each route references a
Kubernetes Service by name, so per-service Service manifests are still required.
There are three ALBs:

| ALB | Exposure | Defined in | Serves |
|---|---|---|---|
| Public frontend ALB | internet-facing | `03-Kubernetes/frontend/gateway.yaml` | frontend pods |
| Admin ALB | Cognito-protected | Terraform (`modules/monitoring-access`), bound via `03-Kubernetes/admin/` | ArgoCD, Grafana, Prometheus, Kibana |
| Internal backend ALB | internal | `03-Kubernetes/services/gateway-internal.yaml` | backend microservices |

### Public frontend Gateway (`frontend/gateway.yaml`) — internet-facing
- `LoadBalancerConfiguration` sets `scheme: internet-facing` and the public subnets.
  Subnet IDs are patched per region by `06-Scripts/04-deploy-app.sh` from the
  public subnet tags, so using the wrong region's subnets gives
  `InvalidSubnetID.NotFound`.
- `TargetGroupConfiguration` sets `targetType: ip` (routes straight to pod IPs),
  health check path `/`, and `lb_cookie` stickiness (24h) so a user keeps hitting
  the same pod.
- The `frontend-gateway` has an **HTTP:80** listener only. The `HTTPRoute`
  `frontend-route` sends `/` → `frontend-service:80`.
- Users reach it through the ALB DNS hostname (no custom domain yet).

### Internal backend Gateway (`services/gateway-internal.yaml`) — private
- `scheme: internal` — only reachable inside the VPC.
- The `HTTPRoute` `services-internal-route` does path-based routing to each backend:
  `/api/users`→user-service:4001, `/api/products`→product-service:4002,
  `/api/cart`→cart-service:4003, `/api/orders`→order-service:4004, and so on.
- Each backend has its own `TargetGroupConfiguration` (for example `/health` as
  the health check path).
- Browsers never call the internal ALB. The frontend's server-side code
  (`lib/api.ts`, `app/api/region/route.ts`) calls it. This keeps backends private
  and avoids CORS.

### Admin ALB (`admin/`) — team-only
- Gateway API cannot attach Cognito, so Terraform creates the admin ALB and its
  target groups (`modules/monitoring-access`). `admin/target-group-bindings.yaml`
  uses `TargetGroupBinding` to register the ArgoCD, Grafana, Prometheus and Kibana
  Service pods into those target groups.
- Observability and admin tooling are reached through this Cognito-protected ALB,
  not through public IPs.

### Why the frontend has no Next.js middleware proxy
The Next.js middleware was removed because it runs on the Edge runtime and cannot
use the AWS SDK. Routing to the backends is handled server-side by the frontend
code above, not by `middleware.ts`.


---

## 9. Disaster recovery — what we built and how it is exercised

### Design: warm standby, Aurora Global Database
- **Primary** us-east-1 serves all traffic. **DR** us-west-2 runs the same EKS +
  app, with Aurora as a **read-only secondary** replicating from the primary.
  Replication is handled by Aurora Global Database.
- The DR frontend is reached through its ALB hostname. No domain is configured,
  so there are **no Route 53 failover records or health checks**. Route 53 is
  gated by `domain_name`, and   the DR cutover is not DNS-based today.
### Operator switches (`06-Scripts/05-dr-failover.sh`)
| Mode | Type | Use when |
|---|---|---|
| `status` | read-only | check the global DB writer, the DR cluster and the DR ALB |
| `drill` | **planned** switchover to DR, no data loss | test the DR path while the primary is healthy |
| `outage` | **unplanned** failover (`--allow-data-loss`) | the primary region is really down |
| `failback` | **planned** switchover to PRIMARY | the primary is healthy again |

- The Aurora writer is moved by the script (no manual `failover-global-cluster`
  needed for normal use). Promotion is always a deliberate operator action and is
  never automatic, because auto-promoting a DB risks split-brain on a transient blip.
- The script scales up the DR node group and deploys the app stack to DR, then prints
  the DR frontend ALB hostname.

### Recovery targets (validated only by running the drill)
- **Planned switchover (`drill`/`failback`):** targets no data loss.
- **Unplanned failover (`outage`):** RPO can be greater than zero, because the last
  writes not yet replicated to us-west-2 may be lost.
- **RTO and RPO figures are targets, not measured facts.** Record actual values
  from a drill before quoting any number. Aurora replication lag is read from
  AWS during `status`, not assumed.

### DR limitations (warm standby)
- The DR region is a warm standby. Redis-backed features (cart/session) depend on
  the DR ElastiCache state and may degrade until the DR build is complete.
- The DR ALB is reached by hostname, so clients must be pointed at it manually
  until a domain and Route 53 cutover exist.


---

## 10. CI/CD, GitOps, and rollback

> Jenkins pipeline files are **[DESIGN]** (the `04-Jenkins/ci-pipeline` and
> `infra-pipeline` folders are scaffolding). ArgoCD manifests **exist**
> (`03-Kubernetes/argocd/`) and define the GitOps flow below.

### 10.1 The GitOps flow (ArgoCD — real manifests)
Defined in `03-Kubernetes/argocd/ecommerce-app.yaml`:
1. CI builds a new image, pushes to ECR, bumps the image tag in the K8s manifests,
   commits to a release branch, opens a PR.
2. A human reviews + merges to `main`.
3. **ArgoCD** polls `main` (every ~3 min), detects the manifests changed, compares
   live cluster vs git, and **syncs** — rolling out the new pods.
4. `syncPolicy.automated`: `prune: true` (delete removed resources),
   `selfHeal: true` (revert manual `kubectl` edits — git is the single source of
   truth). `revisionHistoryLimit: 10` keeps history for rollback.
5. ArgoCD health checks confirm success → Slack notification.

**Why GitOps:** the cluster's desired state lives in git. Every change is a
reviewed commit; drift is auto-corrected; rollback = revert a commit.

### 10.2 Current deployment strategy — `Recreate`
The service deployments use `strategy.type: Recreate` (seen in
`user-service/deployment.yaml`). This stops all old pods before starting new ones
— simple and avoids two schema versions hitting the DB at once, at the cost of a
short downtime window per deploy. Suitable for this project's scale.

### 10.3 How to roll back a bad version (immediate)

**Fastest — Kubernetes native rollback (no rebuild):**
```bash
# See rollout history
kubectl rollout history deployment/user-service-deployment -n ecommerce
# Roll back to the previous revision instantly
kubectl rollout undo deployment/user-service-deployment -n ecommerce
# Or to a specific revision
kubectl rollout undo deployment/user-service-deployment -n ecommerce --to-revision=3
```
This re-points the deployment at the previous ReplicaSet (previous image) — seconds.

**GitOps rollback (clean, auditable):**
```bash
git revert <bad-commit>   # revert the manifest/image-tag change
git push                  # ArgoCD detects the revert and syncs the old version
```
Or in the ArgoCD UI: **History and Rollback** → pick the previous synced revision
(ArgoCD keeps 10). Because `selfHeal` is on, you revert in git — don't `kubectl`
edit, or ArgoCD will undo your manual change.

**Image-tag pin:** if images are tagged per release (`v1.2.3`), rollback is just
setting the manifest image back to the previous tag and letting ArgoCD sync.

### 10.4 Advanced release strategies **[DESIGN]**
These are not yet wired but are the natural next step (would use Argo Rollouts):

- **Blue/Green:** run the new version ("green") alongside the current ("blue") on a
  separate target group. Flip the ALB/Service selector to green once verified.
  Instant rollback = flip back to blue. Needs 2× pods briefly.
- **Canary:** shift a small % of traffic (e.g. 10%) to the new version, watch
  metrics/errors, then ramp 25→50→100%. Auto-rollback if error rate/latency
  SLOs breach. Argo Rollouts + the ALB's weighted target groups implement this.
- **Why not today:** `Recreate` is simpler and the cluster is small. Blue/green or
  canary matter once you need zero-downtime + automated safety gates.

**DR vs app-version rollback — the parallel the question draws:**
- *DR failover* recovers from a **region/infra** outage (`05-dr-failover.sh`:
  switch the Aurora writer and deploy the app to us-west-2).
- *Rollback* recovers from a **bad app version** (`kubectl rollout undo` / git
  revert → previous image). Same philosophy (fast reversible recovery), different
  layer. Planned DR switchovers are rehearsed with `drill`. An unplanned `outage`
  failover can lose the last unreplicated writes, so it is not a free undo.

---

## 11. Idempotency & "one apply per region" (operational design)

- **DR secrets and parameters** are created in us-west-2 by Terraform so DR pods
  find the SSM parameters and Secrets Manager secrets they read directly.
- **ALB hostname discovery** (`alb-discovery.tf`) reads live ALB hostnames from the
  clusters. It was built for the Route 53 records, so it matters again once a
  domain is added.
- **FRESH=1 cleanup** (`06-Scripts/03-terraform.sh <env> <region> apply`) deletes leftover
  CloudWatch log groups, query definitions, and logs buckets from a previous destroy, so a
  fresh apply doesn't fail on existing resources.

- **AWS provider pinned** `~> 5.60` so a provider major bump can't force the WAF
  S3 bucket to replace (which caused `BucketAlreadyExists`).

---

## 12. One-line answers (interview rapid-fire)

- **Why JWT?** Stateless proof of user identity across services, no server session.
- **Why a separate internal key?** JWT proves a user; the internal key proves a
  *service* for private `/internal/*` endpoints.
- **Why Redis?** Offload Aurora for the hottest reads (cart, session) and make
  cross-replica correctness possible (rate limits, idempotency).
- **Why alias A-record, not CNAME?** CNAME is illegal at the apex; ALB has no fixed
  IP; alias A-record returns the ALB's current IPs and auto-follows changes.
- **Why ACM?** Browser-trusted auto-renewing TLS, attached to the ALB once a domain
  exists; regional (DR would need its own us-west-2 cert). Not active today.
- **How do pods get DB creds?** IRSA (SA→IAM via OIDC). Services read the SSM
  SecureStrings and Secrets Manager secrets directly with the AWS SDK. No Kubernetes
  Secret and no CSI mount; no secret in the image.
- **How to roll back fast?** `kubectl rollout undo` (seconds) or git-revert → ArgoCD
  re-syncs the previous version.
- **How does failover work?** `05-dr-failover.sh outage` promotes the us-west-2
  Aurora secondary (`--allow-data-loss`), and the DR app is deployed to us-west-2.
  Users reach the DR ALB by its hostname; no DNS failover is configured today.
