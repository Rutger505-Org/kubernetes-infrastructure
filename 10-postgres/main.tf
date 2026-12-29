terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.25"
    }
  }

  backend "kubernetes" {
    config_path   = "~/.kube/config"
    secret_suffix = "postgres"
  }
}

provider "kubernetes" {
  config_path = "~/.kube/config"
}

locals {
  name = "postgres"
}

resource "kubernetes_namespace" "postgres" {
  metadata {
    name = local.name
  }

  # Deleting it deletes every database.
  lifecycle {
    prevent_destroy = true
  }
}

resource "kubernetes_secret" "backup" {
  metadata {
    name      = "backup-credentials"
    namespace = kubernetes_namespace.postgres.metadata[0].name
  }

  data = {
    ACCESS_KEY_ID     = var.backup_access_key_id
    SECRET_ACCESS_KEY = var.backup_secret_access_key
  }
}

resource "kubernetes_manifest" "object_store" {
  manifest = {
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata = {
      name      = "backups"
      namespace = kubernetes_namespace.postgres.metadata[0].name
    }
    spec = {
      retentionPolicy = var.backup_retention
      configuration = {
        destinationPath = "s3://${var.backup_bucket}/"
        endpointURL     = var.backup_endpoint
        s3Credentials = {
          accessKeyId     = { name = kubernetes_secret.backup.metadata[0].name, key = "ACCESS_KEY_ID" }
          secretAccessKey = { name = kubernetes_secret.backup.metadata[0].name, key = "SECRET_ACCESS_KEY" }
        }
        wal  = { compression = "gzip" }
        data = { compression = "gzip" }
      }
      instanceSidecarConfiguration = {
        # Newer S3 clients send checksums that R2 and other S3 lookalikes don't all accept.
        env = [
          { name = "AWS_REQUEST_CHECKSUM_CALCULATION", value = "when_required" },
          { name = "AWS_RESPONSE_CHECKSUM_VALIDATION", value = "when_required" },
        ]
        resources = {
          requests = { cpu = "10m", memory = "64Mi" }
          limits   = { memory = "384Mi" }
        }
      }
    }
  }
}

resource "kubernetes_manifest" "cluster" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.name
      namespace = kubernetes_namespace.postgres.metadata[0].name
    }
    spec = {
      instances = var.instances
      imageName = var.image

      # local-path volumes stay on their node, so a copy per node is what survives losing one.
      affinity = {
        enablePodAntiAffinity = true
        podAntiAffinityType   = "required"
        topologyKey           = "kubernetes.io/hostname"
      }

      storage = {
        storageClass = var.storage_class
        size         = var.storage_size
      }

      postgresql = {
        # A commit waits for one other copy, so a failover loses nothing. With no other copy up
        # (preferred) writes continue on the primary alone.
        synchronous = {
          method         = "any"
          number         = 1
          dataDurability = "preferred"
        }
        # local-path doesn't enforce sizes: WAL must not fill the node's small root disk. A copy that was
        # off longer than the slot keeps catches up from the backups.
        parameters = {
          shared_buffers         = "64MB"
          max_wal_size           = "512MB"
          wal_keep_size          = "128MB"
          max_slot_wal_keep_size = "1GB"
        }
      }

      resources = {
        requests = { cpu = "50m", memory = var.memory_request }
        limits   = { memory = var.memory_limit }
      }

      plugins = [{
        name          = "barman-cloud.cloudnative-pg.io"
        isWALArchiver = true
        parameters    = { barmanObjectName = kubernetes_manifest.object_store.manifest.metadata.name }
      }]
    }
  }

  # The operator fills in its own parameters next to ours.
  computed_fields = ["metadata.labels", "metadata.annotations", "spec.postgresql.parameters"]

  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  timeouts {
    create = "15m"
    update = "15m"
  }

  # Deleting it deletes every database.
  lifecycle {
    prevent_destroy = true
  }
}

resource "kubernetes_manifest" "scheduled_backup" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "ScheduledBackup"
    metadata = {
      name      = "daily"
      namespace = kubernetes_namespace.postgres.metadata[0].name
    }
    spec = {
      cluster              = { name = local.name }
      schedule             = var.backup_schedule
      immediate            = true
      backupOwnerReference = "cluster"
      method               = "plugin"
      pluginConfiguration  = { name = "barman-cloud.cloudnative-pg.io" }
    }
  }

  depends_on = [kubernetes_manifest.cluster]
}

resource "kubernetes_manifest" "pod_monitor" {
  manifest = {
    apiVersion = "monitoring.coreos.com/v1"
    kind       = "PodMonitor"
    metadata = {
      name      = local.name
      namespace = kubernetes_namespace.postgres.metadata[0].name
    }
    spec = {
      selector            = { matchLabels = { "cnpg.io/cluster" = local.name } }
      podMetricsEndpoints = [{ port = "metrics" }]
    }
  }
}
