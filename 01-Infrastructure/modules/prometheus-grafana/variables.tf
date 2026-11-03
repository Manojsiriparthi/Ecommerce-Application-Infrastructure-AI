variable "enabled" {
  description = "Whether to install kube-prometheus-stack."
  type        = bool
  default     = true
}

variable "grafana_admin_password" {
  description = "Grafana admin password. Set via TF_VAR_grafana_admin_password."
  type        = string
  sensitive   = true
}