variable "cloudnative_pg_chart_version" {
  description = "Chart version of the CloudNativePG operator"
  type        = string
  default     = "0.30.0"
}

variable "barman_cloud_chart_version" {
  description = "Chart version of the Barman Cloud backup plugin"
  type        = string
  default     = "0.9.0"
}
