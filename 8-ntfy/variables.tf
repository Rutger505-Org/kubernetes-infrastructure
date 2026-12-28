variable "hostname" {
  description = "Public hostname (e.g. 'ntfy.rutgerpronk.com')"
  type        = string

  validation {
    condition     = length(var.hostname) > 0
    error_message = "hostname must be set (CI variable NTFY_HOSTNAME)."
  }
}

variable "publish_token" {
  description = "Access token the GitHub webhooks publish with"
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^tk_[a-z0-9]{29}$", var.publish_token))
    error_message = "publish_token must be tk_ plus 29 lowercase letters or digits (CI secret NTFY_PUBLISH_TOKEN)."
  }
}

variable "image" {
  description = "ntfy image"
  type        = string
  default     = "binwiederhier/ntfy:v2.38.4"
}

variable "memory_limit" {
  description = "Memory limit of the pod"
  type        = string
  default     = "64Mi"
}

variable "certificate_issuer" {
  description = "cert-manager ClusterIssuer to use for TLS"
  type        = string
  default     = "letsencrypt-production"
}
