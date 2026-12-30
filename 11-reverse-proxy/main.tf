terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.25"
    }
  }

  backend "kubernetes" {
    config_path   = "~/.kube/config"
    secret_suffix = "reverse-proxy"
  }
}

provider "kubernetes" {
  config_path = "~/.kube/config"
}

locals {
  labels = { app = "reverse-proxy" }

  files = {
    Caddyfile = templatefile("${path.module}/files/Caddyfile.tftpl", {
      domain = var.domain
      routes = var.routes
    })
    "index.html" = templatefile("${path.module}/files/index.html.tftpl", {
      domain = var.domain
      names  = sort(keys(var.routes))
    })
    "reload-on-renewal.sh" = file("${path.module}/files/reload-on-renewal.sh")
  }
}

resource "kubernetes_namespace" "reverse_proxy" {
  metadata {
    name = "reverse-proxy"
  }
}

resource "kubernetes_secret" "cloudflare" {
  metadata {
    name      = "cloudflare"
    namespace = kubernetes_namespace.reverse_proxy.metadata[0].name
  }

  data = {
    api-token = var.cloudflare_api_token
  }
}

# A wildcard, and names that must not be reachable from the internet: only
# possible with a DNS challenge, which the shared issuers don't do.
resource "kubernetes_manifest" "issuer" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Issuer"
    metadata = {
      name      = "letsencrypt-dns"
      namespace = kubernetes_namespace.reverse_proxy.metadata[0].name
    }
    spec = {
      acme = {
        server              = "https://acme-v02.api.letsencrypt.org/directory"
        email               = var.cert_email
        privateKeySecretRef = { name = "letsencrypt-dns" }
        solvers = [{
          dns01 = {
            cloudflare = {
              apiTokenSecretRef = {
                name = kubernetes_secret.cloudflare.metadata[0].name
                key  = "api-token"
              }
            }
          }
        }]
      }
    }
  }
}

resource "kubernetes_manifest" "certificate" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "reverse-proxy-tls"
      namespace = kubernetes_namespace.reverse_proxy.metadata[0].name
    }
    spec = {
      secretName = "reverse-proxy-tls"
      issuerRef = {
        name = kubernetes_manifest.issuer.manifest.metadata.name
        kind = "Issuer"
      }
      dnsNames = [var.domain, "*.${var.domain}"]
    }
  }

  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  timeouts {
    create = "10m"
  }
}

resource "kubernetes_config_map" "files" {
  metadata {
    name      = "reverse-proxy"
    namespace = kubernetes_namespace.reverse_proxy.metadata[0].name
  }

  data = local.files
}

resource "kubernetes_deployment" "caddy" {
  metadata {
    name      = "reverse-proxy"
    namespace = kubernetes_namespace.reverse_proxy.metadata[0].name
  }

  timeouts {
    create = "5m"
    update = "5m"
  }

  spec {
    replicas = 1

    # The new pod answers before the old one goes.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = 1
        max_unavailable = 0
      }
    }

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
        annotations = {
          "checksum/files" = sha256(jsonencode(local.files))
        }
      }

      spec {
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          fs_group        = 65534

          # Caddy announces HTTP/3 on the port it listens on, so that has to be
          # the real 443.
          sysctl {
            name  = "net.ipv4.ip_unprivileged_port_start"
            value = "0"
          }
        }

        container {
          name  = "caddy"
          image = var.image
          args  = ["caddy", "run", "--config", "/etc/caddy/Caddyfile"]

          port {
            name           = "http"
            container_port = 80
          }

          port {
            name           = "https"
            container_port = 443
          }

          port {
            name           = "http3"
            container_port = 443
            protocol       = "UDP"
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
              # The binary carries this capability and doesn't start without it.
              add = ["NET_BIND_SERVICE"]
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 5
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }

          volume_mount {
            name       = "files"
            mount_path = "/etc/caddy"
            read_only  = true
          }

          volume_mount {
            name       = "certificate"
            mount_path = "/certificate"
            read_only  = true
          }

          volume_mount {
            name       = "state"
            mount_path = "/data"
          }

          volume_mount {
            name       = "state"
            mount_path = "/config"
          }
        }

        container {
          name    = "reload-on-renewal"
          image   = var.image
          command = ["sh", "/etc/caddy/reload-on-renewal.sh"]

          resources {
            requests = {
              cpu    = "1m"
              memory = "4Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
              add  = ["NET_BIND_SERVICE"]
            }
          }

          volume_mount {
            name       = "files"
            mount_path = "/etc/caddy"
            read_only  = true
          }

          volume_mount {
            name       = "certificate"
            mount_path = "/certificate"
            read_only  = true
          }
        }

        volume {
          name = "files"
          config_map {
            name = kubernetes_config_map.files.metadata[0].name
          }
        }

        volume {
          name = "certificate"
          secret {
            secret_name = kubernetes_manifest.certificate.manifest.spec.secretName
          }
        }

        volume {
          name = "state"
          empty_dir {}
        }
      }
    }
  }
}

# Not behind Traefik: the router forwards the internet to that one, and some of
# these services have no login. The router must never forward to this address.
resource "kubernetes_service" "caddy" {
  metadata {
    name      = "reverse-proxy"
    namespace = kubernetes_namespace.reverse_proxy.metadata[0].name
  }

  spec {
    type             = "LoadBalancer"
    load_balancer_ip = var.load_balancer_ip
    # Keeps the client's address, for the X-Forwarded-For header.
    external_traffic_policy = "Local"
    selector                = local.labels

    port {
      name = "http"
      port = 80
    }

    port {
      name = "https"
      port = 443
    }

    port {
      name     = "http3"
      port     = 443
      protocol = "UDP"
    }
  }
}
