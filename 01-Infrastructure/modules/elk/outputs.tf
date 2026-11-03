output "elasticsearch_release_name" {
  description = "Elasticsearch Helm release name; empty when ELK is disabled."
  value       = var.enabled ? helm_release.elasticsearch[0].name : ""
}

output "kibana_release_name" {
  description = "Kibana Helm release name; empty when ELK is disabled."
  value       = var.enabled ? helm_release.kibana[0].name : ""
}

output "fluent_bit_release_name" {
  description = "Fluent Bit Helm release name; empty when ELK is disabled."
  value       = var.enabled ? helm_release.fluent_bit_elk[0].name : ""
}

output "elasticsearch_endpoint" {
  description = "Internal Elasticsearch service endpoint; empty when ELK is disabled."
  value       = var.enabled ? "elasticsearch-master.elk.svc.cluster.local:9200" : ""
}

output "kibana_endpoint" {
  description = "Internal Kibana service endpoint; empty when ELK is disabled."
  value       = var.enabled ? "kibana-kibana.elk.svc.cluster.local:5601" : ""
}