# =============================================================================
# EKS Observability Stack — Variables
# =============================================================================

variable "project_name" {
  description = "Project name used for observability AWS resources."
  type        = string
}

variable "region" {
  description = "AWS region for the EKS cluster and alert delivery."
  type        = string
}

variable "vpc_id" {
  description = "VPC hosting the EKS cluster and monitoring ALB."
  type        = string
}

variable "enable_prometheus_grafana" {
  description = "Install kube-prometheus-stack (Prometheus + Grafana + Alertmanager). Default true."
  type        = bool
  default     = true
}

variable "enable_elk" {
  description = "Install ELK stack (Elasticsearch + Kibana + Fluent Bit). Default true."
  type        = bool
  default     = true
}

variable "enable_kubeshark" {
  description = "Install Kubeshark (network traffic analyzer). Default false — resource heavy."
  type        = bool
  default     = false
}

variable "grafana_admin_password" {
  description = "Grafana admin password. Set via TF_VAR_grafana_admin_password."
  type        = string
  sensitive   = true
  default     = "admin"
}

variable "elk_elasticsearch_version" {
  description = "Elasticsearch version for ELK stack."
  type        = string
  default     = "8.15.0"
}

variable "alert_email" {
  description = "Email address for Prometheus Alertmanager notifications (critical alerts). Same as CloudWatch SNS email — but separate delivery path (Alertmanager → SES SMTP)."
  type        = string
  default     = ""
}
