variable "backup_endpoint" {
  description = "S3 endpoint for the backups, outside the house (e.g. 'https://<account>.r2.cloudflarestorage.com')"
  type        = string

  validation {
    condition     = can(regex("^https?://", var.backup_endpoint))
    error_message = "backup_endpoint must be a URL (CI variable POSTGRES_BACKUP_ENDPOINT)."
  }
}

variable "backup_bucket" {
  description = "Bucket for the backups, used by nothing else"
  type        = string

  validation {
    condition     = length(var.backup_bucket) > 0
    error_message = "backup_bucket must be set (CI variable POSTGRES_BACKUP_BUCKET)."
  }
}

variable "backup_access_key_id" {
  description = "Access key with read and write on the bucket"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.backup_access_key_id) > 0
    error_message = "backup_access_key_id must be set (CI secret POSTGRES_BACKUP_ACCESS_KEY_ID)."
  }
}

variable "backup_secret_access_key" {
  description = "Secret of the access key"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.backup_secret_access_key) > 0
    error_message = "backup_secret_access_key must be set (CI secret POSTGRES_BACKUP_SECRET_ACCESS_KEY)."
  }
}

variable "backup_schedule" {
  description = "Cron of the daily full backup, seconds first, in UTC"
  type        = string
  default     = "0 0 11 * * *"
}

variable "backup_retention" {
  description = "How far back a restore can go"
  type        = string
  default     = "30d"
}

variable "instances" {
  description = "Copies of the database, at most one per node"
  type        = number
  default     = 3
}

variable "image" {
  description = "PostgreSQL image (https://github.com/cloudnative-pg/postgres-containers)"
  type        = string
  default     = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie"
}

variable "storage_class" {
  description = "Storage class of the volumes"
  type        = string
  default     = "local-path"
}

variable "storage_size" {
  description = "Size of each volume. local-path does not enforce it"
  type        = string
  default     = "5Gi"
}

variable "memory_request" {
  description = "Memory reserved per copy"
  type        = string
  default     = "192Mi"
}

variable "memory_limit" {
  description = "Memory limit per copy"
  type        = string
  default     = "512Mi"
}
