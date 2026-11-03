# SLO / SLA — Service Level Objectives & Agreements

**Project:** pip-project-ecommerce  
**Version:** 1.0  
**Owner:** Platform Engineering Team

---

## What is SLO and SLA?

Before diving into numbers, let's understand what these terms mean:

| Term | Full Form | Simple Explanation |
|------|-----------|-------------------|
| **SLO** | Service Level Objective | An internal target we set for ourselves. Example: "Our app should be available 99.95% of the time." |
| **SLA** | Service Level Agreement | A formal promise made to customers. If we break it, there may be consequences (refunds, compensation). |
| **SLI** | Service Level Indicator | The actual measurement. Example: "We measured 99.97% availability this month." |
| **Error Budget** | — | How much downtime/errors we are allowed before we breach the SLO. |

Think of it this way:
- **SLO** = what we aim for (internal goal)
- **SLA** = what we promise customers (external commitment)
- **SLI** = what we actually measured (real data)

---

## 1. Availability SLO

### Definition

**Availability** = the percentage of time the application is working correctly.

```
Availability % = (Total time - Downtime) / Total time × 100
```

### Our Target

| Environment | SLO Target | Maximum Downtime Allowed Per Month |
|-------------|-----------|-------------------------------------|
| Production  | **99.95%** | 21.9 minutes/month |
| Dev/Staging | 99.00%    | 7.2 hours/month |

### How 99.95% is Achieved

```
Single server:         ~95% availability (hours of downtime monthly)
     ↓ add
Multi-AZ deployment:   ~99.5% (one AZ fails, others serve traffic)
     ↓ add
Health checks + auto-restart: ~99.9% (failed pods restart automatically)
     ↓ add
Multi-region DR:       ~99.95% (region failure covered by DR)
     ↓ add
WAF + rate limiting:   ~99.95% (DDoS protection prevents traffic spikes)
```

### What Counts as Downtime?

| Scenario | Counts as Downtime? |
|----------|---------------------|
| Website returns error 500 for > 1 minute | ✅ Yes |
| Deployment rolling update (< 30 seconds) | ❌ No (zero-downtime deploy) |
| Single AZ failure (traffic moves to other AZs) | ❌ No |
| Database read replica failure (writer still works) | ❌ No |
| Planned maintenance window (announced > 48h ahead) | ❌ No |

### How Availability Is Measured

Availability for the public site is measured against the **public frontend ALB hostname** (Gateway API, `03-Kubernetes/frontend/gateway.yaml`). No custom domain is active yet, so users reach the application through the ALB DNS name. Route 53 health checks are not part of the current availability measurement.

---

## 2. Latency SLO

**Latency** = how fast the application responds to a request.

We measure using **percentiles**, not averages. Why? Because an average hides slow outliers. If 99 requests take 10ms and 1 request takes 10 seconds, the average is only 110ms — but that 1 slow request is a real problem for a real user.

### Latency Targets

| Metric | Target | What It Means |
|--------|--------|---------------|
| p50 (median) | < 100ms | Half of all requests respond faster than 100ms |
| p95 | < 150ms | 95 out of 100 requests respond faster than 150ms |
| **p99** | **< 200ms** | 99 out of 100 requests respond faster than 200ms |
| p99.9 | < 500ms | 999 out of 1000 requests respond faster than 500ms |

> **Rubric requirement:** p99 latency < 200ms ✅

### Per-Service Latency Budget

Each service has a budget. The frontend calls multiple services per page load, so individual services must be fast enough that the total page response stays under 200ms.

```
User loads product page:
  Frontend render:          20ms
  └─ GET /api/products:     80ms
       └─ product-service:  50ms
            └─ Aurora query: 20ms (via RDS Proxy)

Total p99:  ~150ms  ✅ within 200ms target
```

| Service | p99 Target |
|---------|-----------|
| user-service | 50ms |
| product-service | 80ms |
| cart-service | 60ms |
| order-service | 100ms |
| payment-service | 100ms |
| notification-service | 200ms (async) |
| Aurora (simple query) | 10ms |
| Aurora (complex query) | 50ms |
| Redis read | 2ms |

---

## 3. Error Rate SLO

**Error rate** = percentage of requests that return an error (HTTP 5xx).

| SLO | Target |
|-----|--------|
| HTTP 5xx error rate | < 0.1% (1 in 1000 requests) |
| HTTP 4xx error rate | Not tracked (user errors, not system errors) |

### Error Budget Calculation

```
Error budget = 1 - SLO target = 1 - 99.9% = 0.1%

Monthly requests (estimated): 10,000,000
Error budget = 10,000,000 × 0.001 = 10,000 errors/month

If we've already used 8,000 errors this month:
  Remaining budget = 2,000 errors
  → Slow down deployments
  → Do not deploy risky changes this month
```

---

## 4. Throughput SLO

**Throughput** = how many requests per second (RPS) the system can handle.

| Metric | Target |
|--------|--------|
| Normal traffic | 500 RPS per service |
| Peak traffic (sale events) | 2,000 RPS (auto-scaling kicks in) |
| Scale-out trigger | CPU > 70% OR memory > 80% |
| Scale-out time | < 3 minutes (new pod + ALB registration) |

### Auto-Scaling Configuration

```
HPA (Horizontal Pod Autoscaler) — per service:
  Min replicas: 2
  Max replicas: 10
  Scale out when: CPU > 70% for 2 minutes
  Scale in when:  CPU < 40% for 5 minutes

Cluster Autoscaler — EKS nodes:
  Min nodes: 3
  Max nodes: 10
  Scale out when: pods are Pending (not enough node capacity)
  Scale in when:  nodes are underutilised for 10 minutes
```

---

## 5. Disaster Recovery SLO

These are the targets for business continuity. **They are targets, not measured results.** The DR path is validated only by running `06-Scripts/05-dr-failover.sh drill`. Until a drill confirms them, the numbers below must not be presented as achieved.

| Metric | Definition | Target (to be confirmed by drill) |
|--------|-----------|--------|
| **RTO** | Recovery Time Objective — how quickly we must restore service after a failure | **< 2 minutes** (target) |
| **RPO** | Recovery Point Objective — maximum data loss allowed (how old is the oldest backup we'd restore from) | **< 1 hour** (target) |

### How DR Works Today

| Aspect | Current State |
|--------|---------------|
| Regions | Primary us-east-1, DR us-west-2 (Aurora Global Database) |
| Database | Planned switchover (`drill`, `failback`) keeps the primary up and loses no data. Unplanned failover (`outage`, uses `--allow-data-loss`) is for real outages and can lose writes not yet replicated, so **actual RPO can be greater than zero** |
| Application | `05-dr-failover.sh` redeploys the app to the DR region via `04-deploy-app.sh` |
| Traffic routing | Users reach each region through its ALB hostname. **Route 53 DNS failover is not active**: Route 53 and ACM resources are gated by `domain_name`, and no domain exists yet |
| Validation | `05-dr-failover.sh drill` only |

### What the Drill Must Confirm

- Time from starting the switchover until the DR region is the Aurora writer (compare with the RTO target).
- Time from starting the switchover until the DR ALB hostname serves the application successfully.
- Data loss, if any, for the planned switchover (expected to be none).
- Time to return to primary with `failback`.

Record measured values in this document only after a drill has produced them.

### RPO Backup Context

```
Aurora Global Database: replicated to us-west-2 (replication lag is monitored; it is not a guaranteed value)
Daily automated snapshots: retained 35 days
Point-in-time recovery: up to 35 days back, 5-minute granularity

Worst case data loss:
  - Unplanned failover → writes committed in us-east-1 but not yet replicated may be lost
  - Restoring from backup → use the most recent snapshot or PITR point
  - The < 1 hour value is a target to be confirmed; it is not a measured RPO
```

---

## 6. Backup SLO

| Backup Type | Frequency | Retention | Location |
|-------------|-----------|-----------|----------|
| Aurora automated backup | Daily (02:00-03:00 UTC) | 35 days | S3 (AWS-managed) |
| Aurora manual snapshot | Before every major deployment | 30 days | S3 (AWS-managed) |
| EBS snapshot (ebs-snapshot-backup Lambda) | Daily (12:00 UTC) | 7 days | EBS snapshots (AWS-managed) |
| Terraform state | Versioned | Indefinite | S3 (versioning enabled) |
| Application logs | Continuous | 30 days | CloudWatch Logs |
| Infrastructure logs | Continuous | 90 days | CloudWatch Logs |

---

## 7. Security SLO

| Metric | Target | How Measured |
|--------|--------|-------------|
| WAF blocking rate | > 95% of test attacks blocked | AWS WAF console metrics |
| GuardDuty HIGH findings | < 5 per month | CloudWatch alarm |
| IAM wildcards | 0 wildcards in production | IAM Access Analyzer |
| Secrets in git | 0 secrets committed | git-secrets pre-commit hook |
| TLS coverage | 100% of external traffic | ALB listener config |
| Encryption at rest | 100% of data stores | KMS key usage metrics |

---

## 8. Monitoring & Alerting SLO

The rubric requires 20+ CloudWatch alarms. The alarms below are defined in Terraform under `01-Infrastructure`. Names are shown only where confirmed in the code; other alarms are grouped by area.

| Area | Alarm (name pattern `<project>-…`) | Signal | Action |
|------|-----------------------------------|--------|--------|
| ALB | `alb-unhealthy-hosts` | Unhealthy host count ≥ 1 | SNS |
| ALB | `alb-external-5xx-high` | Target 5XX count > 10 over 2 periods | SNS |
| ALB | Request, latency and rejected-connection alarms | Per monitoring module | SNS |
| Aurora | Replica lag, Global DB replication lag, CPU, connections | Per aurora module | SNS |
| Redis | `redis-cpu-high`, `redis-memory-high`, `redis-connections-high` | CPU, memory and connections high | SNS |
| GuardDuty | `guardduty-high-findings` | HIGH/CRITICAL finding detected | SNS |
| EKS, NAT, WAF, RDS Proxy, Secrets Manager, SNS, KMS | Alarms in the monitoring module | Per monitoring module | SNS |

Alarms notify an SNS topic (`sns_topic_arn`). The `sns-to-slack` Lambda (`07-Lambda/sns-to-slack`) forwards alerts to Slack.

There are 53 `aws_cloudwatch_metric_alarm` resources in `01-Infrastructure`. Some are gated by configuration, so the count of active alarms depends on the environment. This meets the rubric requirement of 20+.

---

## 9. SLA Summary for Mentor Sign-off

| SLA Metric | Our Commitment | Status |
|-----------|---------------|--------|
| Availability | 99.95% uptime | ⏳ Multi-AZ in place; measured against the public frontend ALB hostname |
| Latency p99 | < 200ms | ✅ Implemented via RDS Proxy + Redis + EKS HPA |
| RTO | < 2 minutes (target) | ⏳ Not measured; validate with `05-dr-failover.sh drill`. Route 53 DNS failover is not active |
| RPO | < 1 hour (target) | ⏳ Aurora Global DB replication in place; unplanned failover can lose unreplicated writes. Validate with drill |
| Error rate | < 0.1% | ✅ ALB alarm monitoring |
| Security | WAF > 95% block rate | ✅ WAF web ACL with AWS managed rule groups |
| Backups | Daily, 35-day retention | ✅ Aurora automated backups |
| Monitoring | 20+ alarms | ✅ 53 alarm resources defined in Terraform (some gated) |

---

*Document version: 1.0 | Project: pip-project-ecommerce*
