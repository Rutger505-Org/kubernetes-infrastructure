terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.25"
    }
  }

  backend "kubernetes" {
    config_path   = "~/.kube/config"
    secret_suffix = "rbac"
  }
}

provider "kubernetes" {
  config_path = "~/.kube/config"
}

resource "kubernetes_cluster_role" "log_reader" {
  metadata {
    name = "log-reader"
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "pods/log", "events"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "replicasets", "statefulsets"]
    verbs      = ["get", "list", "watch"]
  }

  # Read-only resource metrics for diagnosing node and pod memory/CPU usage.
  rule {
    api_groups = ["metrics.k8s.io"]
    resources  = ["nodes", "pods"]
    verbs      = ["get", "list", "watch"]
  }

  # Proxy only the in-cluster Prometheus Service to query metrics and inspect
  # scrape targets; no access to secrets or other API proxy paths is granted.
  rule {
    api_groups = [""]
    resources  = ["services/proxy"]
    # The API server's proxy route includes the port, and RBAC matches the
    # service/<name>:<port> name as requested by kubectl get --raw.
    resource_names = ["kube-prometheus-stack-prometheus:9090"]
    verbs          = ["get"]
  }

  # Services and namespaces are needed to inspect LoadBalancer IPs and
  # mc-router's routing annotations while validating deployments.
  rule {
    api_groups = [""]
    resources  = ["services", "namespaces", "persistentvolumeclaims"]
    verbs      = ["get", "list", "watch"]
  }
}

# Bound to a user name instead of a service account: the user is the CN of a
# client certificate signed by the k3s client CA. That CA survives a cluster
# rebuild (K3S_CA_BUNDLE in homelab-infrastructure) and a user name has no
# UID, so the kubeconfig keeps working after a reinstall. See the README.
resource "kubernetes_cluster_role_binding" "readonly" {
  metadata {
    name = "readonly-log-reader"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.log_reader.metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = "readonly"
  }
}

# GitHub Actions of this repo and the apps (org secret KUBECONFIG). Cluster-admin
# because it applies CRDs, RBAC and namespaces. A user of its own instead of
# k3s's admin certificate: that one expires yearly and its rights cannot be
# taken away.
resource "kubernetes_cluster_role_binding" "github_actions" {
  metadata {
    name = "github-actions-cluster-admin"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = "github-actions"
  }
}
