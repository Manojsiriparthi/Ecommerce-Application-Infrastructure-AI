output "release_name" {
  description = "Argo CD Helm release name"
  value       = helm_release.argocd.name
}