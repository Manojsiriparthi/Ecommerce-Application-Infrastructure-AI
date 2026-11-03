terraform {
  required_providers {
    helm = {
      source = "hashicorp/helm"
    }
  }
}

resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  namespace        = "argocd"
  create_namespace = true
  version          = "6.7.3"
  values           = [file("${path.module}/values.yaml")]
  force_update     = true
  cleanup_on_fail  = true
  atomic           = true
  timeout          = 900
}