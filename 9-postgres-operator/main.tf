terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.25"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.12"
    }
  }

  backend "kubernetes" {
    config_path   = "~/.kube/config"
    secret_suffix = "postgres-operator"
  }
}

provider "kubernetes" {
  config_path = "~/.kube/config"
}

provider "helm" {
  kubernetes {
    config_path = "~/.kube/config"
  }
}

locals {
  # A failover needs the operator and the plugin, so neither may be down together with the primary's
  # node: two of each, on different nodes. With one, a failover waits 5 minutes for Kubernetes to move it.
  redundancy = {
    for app in ["cloudnative-pg", "plugin-barman-cloud"] : app => {
      replicaCount = 2
      affinity = {
        podAntiAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = [{
            topologyKey   = "kubernetes.io/hostname"
            labelSelector = { matchLabels = { "app.kubernetes.io/name" = app } }
          }]
        }
      }
      # Default 300 s. Back to two soon after a node is lost.
      tolerations = [
        for taint in ["not-ready", "unreachable"] : {
          key               = "node.kubernetes.io/${taint}"
          operator          = "Exists"
          effect            = "NoExecute"
          tolerationSeconds = 30
        }
      ]
    }
  }
}

# Separate from 10-postgres: its manifests can only be planned once these CRDs exist.
resource "helm_release" "cloudnative_pg" {
  name             = "cloudnative-pg"
  repository       = "https://cloudnative-pg.github.io/charts"
  chart            = "cloudnative-pg"
  namespace        = "cnpg-system"
  create_namespace = true
  version          = var.cloudnative_pg_chart_version

  wait = true

  values = [yamlencode(merge(local.redundancy["cloudnative-pg"], {
    # Stop one before starting its replacement: with a node off there is no third node for it.
    # The plugin's chart always uses Recreate.
    updateStrategy = {
      type          = "RollingUpdate"
      rollingUpdate = { maxSurge = 0, maxUnavailable = 1 }
    }
    resources = {
      requests = { cpu = "10m", memory = "64Mi" }
      limits   = { memory = "256Mi" }
    }
  }))]
}

# Must run in the operator's namespace. Gets its certificates from cert-manager.
resource "helm_release" "barman_cloud" {
  name       = "plugin-barman-cloud"
  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "plugin-barman-cloud"
  namespace  = helm_release.cloudnative_pg.namespace
  version    = var.barman_cloud_chart_version

  wait = true

  values = [yamlencode(merge(local.redundancy["plugin-barman-cloud"], {
    resources = {
      requests = { cpu = "10m", memory = "32Mi" }
      limits   = { memory = "128Mi" }
    }
  }))]
}
