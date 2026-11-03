terraform {
  required_providers {
    helm = {
      source = "hashicorp/helm"
    }
  }
}

resource "helm_release" "elasticsearch" {
  count            = var.enabled ? 1 : 0
  name             = "elasticsearch"
  repository       = "https://helm.elastic.co"
  chart            = "elasticsearch"
  namespace        = "elk"
  create_namespace = true
  version          = var.elasticsearch_version
  force_update     = true
  cleanup_on_fail  = true
  atomic           = true
  timeout          = 900

  set {
    name  = "replicas"
    value = "1"
  }
  set {
    name  = "resources.requests.cpu"
    value = "500m"
  }
  set {
    name  = "resources.requests.memory"
    value = "2Gi"
  }
  set {
    name  = "resources.limits.cpu"
    value = "1000m"
  }
  set {
    name  = "resources.limits.memory"
    value = "3Gi"
  }
  set {
    name  = "volumeClaimTemplate.resources.requests.storage"
    value = "30Gi"
  }
  set {
    name  = "esConfig.elasticsearch.yml"
    value = "xpack.security.enabled: false\nxpack.ml.enabled: false"
  }
}

resource "helm_release" "kibana" {
  count            = var.enabled ? 1 : 0
  name             = "kibana"
  repository       = "https://helm.elastic.co"
  chart            = "kibana"
  namespace        = "elk"
  version          = var.elasticsearch_version
  force_update     = true
  cleanup_on_fail  = true
  atomic           = true
  timeout          = 600

  set {
    name  = "service.type"
    value = "ClusterIP"
  }
  set {
    name  = "kibanaConfig.kibana\\.yml"
    value = "server.basePath: /kibana\nserver.rewriteBasePath: false"
  }
  set {
    name  = "healthCheckPath"
    value = "/kibana/api/status"
  }
  set {
    name  = "resources.requests.cpu"
    value = "200m"
  }
  set {
    name  = "resources.requests.memory"
    value = "512Mi"
  }
  set {
    name  = "resources.limits.cpu"
    value = "500m"
  }
  set {
    name  = "resources.limits.memory"
    value = "1Gi"
  }

  depends_on = [helm_release.elasticsearch]
}

resource "helm_release" "fluent_bit_elk" {
  count            = var.enabled ? 1 : 0
  name             = "fluent-bit"
  repository       = "https://fluent.github.io/helm-charts"
  chart            = "fluent-bit"
  namespace        = "elk"
  version          = "0.46.0"
  force_update     = true
  cleanup_on_fail  = true
  atomic           = true
  timeout          = 300

  set {
    name  = "config.outputs"
    value = <<-OUTPUT
      [OUTPUT]
        Name              es
        Match             kube.*
        Host              elasticsearch-master.elk.svc.cluster.local
        Port              9200
        Index             kubernetes-logs
        Type              _doc
        Suppress_Type_Name On
        Replace_Tag       On
    OUTPUT
  }
  set {
    name  = "config.inputs"
    value = <<-INPUT
      [INPUT]
        Name              tail
        Path              /var/log/containers/*.log
        Parser            docker
        Tag               kube.*
        Refresh_Interval  5
        Mem_Buf_Limit     10MB
        Skip_Long_Lines   On
    INPUT
  }

  depends_on = [helm_release.elasticsearch]
}