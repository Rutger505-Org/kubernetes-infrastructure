terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.25"
    }
  }

  backend "kubernetes" {
    config_path   = "~/.kube/config"
    secret_suffix = "ntfy"
  }
}

provider "kubernetes" {
  config_path = "~/.kube/config"
}

locals {
  port = 8080

  config = yamlencode({
    base-url     = "https://${var.hostname}"
    listen-http  = ":${local.port}"
    behind-proxy = true
    web-root     = "disable"

    # Rebuilt from the lists below on every start
    auth-file           = "/var/lib/ntfy/user.db"
    auth-default-access = "deny-all"
    # Hash of a random password nobody has: ntfy requires one, only the token is used
    auth-users  = ["github:$2a$10$YTW/E7FO1XLljf9p61VkJ.CRd7OQs5j/C90lakcHoL.pTMN5ptyRy:user"]
    auth-tokens = ["github:${var.publish_token}:GitHub webhooks"]
    auth-access = [
      "github:rutger505-*:write-only",
      "everyone:rutger505-*:read-only",
    ]

    # Traefik's Service has externalTrafficPolicy Cluster: every client arrives with a node's IP and counts as
    # the same visitor, so the defaults meant for one visitor are too tight
    visitor-request-limit-burst     = 300
    visitor-request-limit-replenish = "1s"
    visitor-subscription-limit      = 200
  })
}

resource "kubernetes_namespace" "ntfy" {
  metadata {
    name = "ntfy"
  }
}

resource "kubernetes_secret" "config" {
  metadata {
    name      = "ntfy-config"
    namespace = kubernetes_namespace.ntfy.metadata[0].name
  }

  data = {
    "server.yml" = local.config
  }
}

resource "kubernetes_deployment" "ntfy" {
  metadata {
    name      = "ntfy"
    namespace = kubernetes_namespace.ntfy.metadata[0].name
  }

  timeouts {
    create = "3m"
    update = "3m"
  }

  spec {
    # Messages live in memory: a second replica would miss the ones the first received
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "ntfy"
      }
    }

    template {
      metadata {
        labels = {
          app = "ntfy"
        }
        annotations = {
          "checksum/config" = nonsensitive(sha256(local.config))
        }
      }

      spec {
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          fs_group        = 65534
        }

        container {
          name  = "ntfy"
          image = var.image
          args  = ["serve"]

          port {
            container_port = local.port
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = var.memory_limit
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          readiness_probe {
            http_get {
              path = "/v1/health"
              port = local.port
            }
          }

          liveness_probe {
            http_get {
              path = "/v1/health"
              port = local.port
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/ntfy"
            read_only  = true
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/lib/ntfy"
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret.config.metadata[0].name
          }
        }

        volume {
          name = "data"
          empty_dir {}
        }
      }
    }
  }
}

resource "kubernetes_service" "ntfy" {
  metadata {
    name      = "ntfy"
    namespace = kubernetes_namespace.ntfy.metadata[0].name
  }

  spec {
    selector = {
      app = "ntfy"
    }

    port {
      name        = "http"
      port        = 80
      target_port = local.port
    }
  }
}

resource "kubernetes_manifest" "certificate" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "ntfy-tls"
      namespace = kubernetes_namespace.ntfy.metadata[0].name
    }
    spec = {
      secretName = "ntfy-tls"
      issuerRef = {
        name = var.certificate_issuer
        kind = "ClusterIssuer"
      }
      dnsNames = [var.hostname]
    }
  }
}

resource "kubernetes_manifest" "ingressroute" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "ntfy"
      namespace = kubernetes_namespace.ntfy.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [
        {
          match = "Host(`${var.hostname}`)"
          kind  = "Rule"
          services = [
            {
              name = kubernetes_service.ntfy.metadata[0].name
              port = 80
            }
          ]
        }
      ]
      tls = {
        secretName = "ntfy-tls"
      }
    }
  }

  depends_on = [kubernetes_manifest.certificate]
}
