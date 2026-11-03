variable "enabled" {
  description = "Whether to install Elasticsearch, Kibana, and Fluent Bit."
  type        = bool
  default     = true
}

variable "elasticsearch_version" {
  description = "Pinned Elastic chart version for Elasticsearch and Kibana."
  type        = string
  default     = "8.15.0"
}