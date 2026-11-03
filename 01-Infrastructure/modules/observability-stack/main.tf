# =============================================================================
# EKS Observability Stack
# =============================================================================
# INSTALLS:
#   1. Prometheus + Grafana   → reusable Terraform module
#   2. ELK                    → reusable Terraform module
#   3. Kubeshark              → optional Helm release
#   4. Argo CD                → installed by eks-addons
#
# EXPOSES: nothing directly. The team-only admin ALB (Argo CD, Grafana,
# Prometheus, Kibana, Kubeshark, Goldilocks, Kubecost) lives in
# modules/monitoring-access and requires a Cognito login.
# =============================================================================

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    helm = {
      source = "hashicorp/helm"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

module "prometheus_grafana" {
  source = "../prometheus-grafana"

  enabled                = var.enable_prometheus_grafana
  grafana_admin_password = var.grafana_admin_password
}

module "elk" {
  source = "../elk"

  enabled               = var.enable_elk
  elasticsearch_version = var.elk_elasticsearch_version
}

# =============================================================================
# 3. ARGO CD (GitOps CD)
# =============================================================================
# Argo CD itself is managed by 01-Infrastructure/modules/eks-addons.
# Its team-only access route is managed by modules/monitoring-access.
# =============================================================================
# 4. KUBESHARK (network traffic analyzer — optional)
# =============================================================================
resource "helm_release" "kubeshark" {
  count            = var.enable_kubeshark ? 1 : 0
  name             = "kubeshark"
  repository       = "https://kubeshark.github.io/helm-charts"
  chart            = "kubeshark"
  namespace        = "kubeshark"
  create_namespace = true
  version          = "1.0.0"
  force_update     = true
  cleanup_on_fail  = true
  atomic           = true
  timeout          = 600

  set {
    name  = "tap.namespaces"
    value = "ecommerce"
  }
  set {
    name  = "hub.frontend.port"
    value = "8899"
  }
}

# =============================================================================
# OUTPUTS
# =============================================================================

