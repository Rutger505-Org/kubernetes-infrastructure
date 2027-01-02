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
    secret_suffix = "monitoring"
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
  alertmanager_secrets_dir = "/etc/alertmanager/secrets/${kubernetes_secret.alertmanager_urls.metadata[0].name}"
  watchdog_enabled         = var.watchdog_ping_url != ""
  discord_mention          = var.discord_user_id != "" ? "<@${var.discord_user_id}>" : ""
  # Alert annotation template: the k3s node behind an ip:port `instance`.
  node_of_instance = "{{ with printf \"kube_node_info{internal_ip='%s'}\" (reReplaceAll \":.*\" \"\" $labels.instance) | query }}{{ . | first | label \"node\" }}{{ else }}{{ $labels.instance }}{{ end }}"
}

resource "kubernetes_namespace" "monitoring" {
  metadata {
    name = "monitoring"
  }
}

# Alertmanager reads these URLs from files so they never end up in the rendered
# Alertmanager configuration or in the helm release values.
resource "kubernetes_secret" "alertmanager_urls" {
  metadata {
    name      = "alertmanager-urls"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }

  data = merge(
    { "discord-webhook-url" = var.discord_webhook_url },
    local.watchdog_enabled ? { "watchdog-ping-url" = var.watchdog_ping_url } : {},
  )
}

resource "kubernetes_secret" "pve_exporter" {
  metadata {
    name      = "pve-exporter-config"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }

  data = {
    "pve.yml" = yamlencode({
      default = {
        user        = var.proxmox_token_user
        token_name  = var.proxmox_token_name
        token_value = var.proxmox_token_value
        verify_ssl  = var.proxmox_verify_ssl
      }
    })
  }
}

resource "kubernetes_deployment" "pve_exporter" {
  metadata {
    name      = "pve-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app = "pve-exporter"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "pve-exporter"
      }
    }

    template {
      metadata {
        labels = {
          app = "pve-exporter"
        }
        # The exporter only reads its config file at start-up, so a rotated
        # token needs a new pod.
        annotations = {
          "checksum/config" = sha256(kubernetes_secret.pve_exporter.data["pve.yml"])
        }
      }

      spec {
        container {
          name  = "pve-exporter"
          image = "prompve/prometheus-pve-exporter:${var.pve_exporter_version}"

          port {
            name           = "http"
            container_port = 9221
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/prometheus"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret.pve_exporter.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_service" "pve_exporter" {
  metadata {
    name      = "pve-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }

  spec {
    selector = {
      app = "pve-exporter"
    }

    port {
      name        = "http"
      port        = 9221
      target_port = 9221
    }
  }
}

resource "helm_release" "blackbox_exporter" {
  name       = "blackbox-exporter"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus-blackbox-exporter"
  namespace  = kubernetes_namespace.monitoring.metadata[0].name
  version    = var.blackbox_chart_version

  wait    = true
  timeout = 300

  set {
    name  = "resources.requests.memory"
    value = "32Mi"
  }

  set {
    name  = "resources.limits.memory"
    value = "64Mi"
  }
}

# Proxmox and the HTTP probes are static targets outside Kubernetes, so they
# cannot be discovered by ServiceMonitors. Both exporters use the multi-target
# pattern: the real target is passed as the `target` URL parameter.
resource "kubernetes_secret" "additional_scrape_configs" {
  metadata {
    name      = "additional-scrape-configs"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }

  data = {
    "prometheus-additional.yaml" = yamlencode(concat([
      {
        job_name     = "proxmox"
        metrics_path = "/pve"
        params = {
          module  = ["default"]
          cluster = ["1"]
          node    = ["1"]
        }
        # An unreachable host has no metrics to take its name from, so the name
        # comes from the target list.
        static_configs = [
          for name, address in var.proxmox_targets : {
            targets = [address]
            labels  = { instance = name }
          }
        ]
        relabel_configs = [
          {
            source_labels = ["__address__"]
            target_label  = "__param_target"
          },
          {
            target_label = "__address__"
            replacement  = "pve-exporter.monitoring.svc.cluster.local:9221"
          }
        ]
      },
      {
        job_name     = "blackbox-http"
        metrics_path = "/probe"
        params = {
          module = ["http_2xx"]
        }
        static_configs = [
          {
            # Grafana is LAN-only, so it is probed on its in-cluster Service.
            targets = concat(var.probe_targets, ["http://kube-prometheus-stack-grafana.monitoring.svc/api/health"])
          }
        ]
        relabel_configs = [
          {
            source_labels = ["__address__"]
            target_label  = "__param_target"
          },
          {
            source_labels = ["__param_target"]
            target_label  = "instance"
          },
          {
            target_label = "__address__"
            replacement  = "blackbox-exporter-prometheus-blackbox-exporter.monitoring.svc.cluster.local:9115"
          }
        ]
      },
      {
        # The k3s nodes already run node exporter via kube-prometheus-stack.
        # Scrape the VMs that run node_exporter in homelab-infrastructure.
        job_name = "node-vms"
        static_configs = [
          {
            # 9101: the services of rocky's login user (T3 Code, WhatsApp, agents).
            targets = ["192.168.178.214:9100", "192.168.178.218:9100", "192.168.178.218:9101"]
          }
        ]
      }
    ]))
  }
}

resource "helm_release" "kube_prometheus_stack" {
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  namespace  = kubernetes_namespace.monitoring.metadata[0].name
  version    = var.kube_prometheus_stack_version

  wait    = true
  timeout = 900

  values = [yamlencode({
    # k3s runs the control plane as one embedded process and does not expose
    # these components' metrics, so their ServiceMonitors would alert forever.
    kubeControllerManager = { enabled = false }
    kubeScheduler         = { enabled = false }
    kubeEtcd              = { enabled = false }
    kubeProxy             = { enabled = false }

    # One k3s process serves the metrics of every component on both the API
    # server's and the kubelet's endpoint: keep the first, or all are stored twice.
    kubelet = {
      serviceMonitor = {
        metricRelabelings = [
          {
            action       = "drop"
            sourceLabels = ["__name__"]
            regex        = "(apiserver|etcd|scheduler|workqueue)_.+"
          },
          # The chart's own default, which this list replaces.
          {
            action       = "drop"
            sourceLabels = ["__name__", "le"]
            regex        = "(csi_operations|storage_operation_duration)_seconds_bucket;(0.25|2.5|15|25|120|600)(\\.0)?"
          }
        ]
      }
    }

    # The stock node alerts only print `instance`: name the node, not its address.
    "prometheus-node-exporter" = {
      prometheus = {
        monitor = {
          relabelings = [
            {
              sourceLabels = ["__meta_kubernetes_pod_node_name"]
              targetLabel  = "instance"
            }
          ]
        }
      }
    }

    # Two nodes can never absorb a whole node failing; these would fire forever.
    defaultRules = {
      disabled = {
        KubeMemoryOvercommit = true
        KubeCPUOvercommit    = true

        # Both fire on one missed watchdog ping. Replaced by NotificationsFailing.
        AlertmanagerFailedToSendAlerts        = true
        AlertmanagerClusterFailedToSendAlerts = true
      }
      # The API servers' scrape targets carry no node name, so these two look it
      # up by address when they fire.
      additionalRuleAnnotations = {
        KubeClientCertificateExpiration = {
          summary     = "A kubeconfig for the Kubernetes API is about to expire"
          description = "k3s renews its own certificates when it restarts, but never a copy in a kubeconfig. If this only fires during deploys, it is the KUBECONFIG secret of GitHub Actions: issue a new one with 4-rbac/README.md."
        }
        KubeClientErrors = {
          description = "The API server on ${local.node_of_instance} gets errors on {{ $value | humanizePercentage }} of its own API requests."
        }
        KubeAggregatedAPIErrors = {
          description = "The API server on ${local.node_of_instance} reports {{ $labels.reason }} errors for aggregated API {{ $labels.name }}."
        }
      }
    }

    # Rendered by the chart in the same release that installs the
    # PrometheusRule CRD; a separate kubernetes_manifest would fail to plan on
    # the first apply because the CRD does not exist yet.
    additionalPrometheusRulesMap = {
      homelab = {
        groups = [
          {
            name = "proxmox"
            rules = [
              {
                alert  = "ProxmoxExporterDown"
                expr   = "up{job=\"proxmox\"} == 0"
                for    = "5m"
                labels = { severity = "critical" }
                annotations = {
                  summary     = "Proxmox exporter cannot reach {{ $labels.instance }}"
                  description = "No Proxmox metrics for 5 minutes. The host is down, or the API token is invalid."
                }
              },
              # Every host in the Proxmox cluster reports the whole cluster, so
              # the rules below aggregate by id to alert once per object, and
              # keep working while one host is down.
              {
                alert  = "ProxmoxNodeDown"
                expr   = "max by (id) (pve_up{id=~\"node/.*\"}) == 0"
                for    = "5m"
                labels = { severity = "critical" }
                annotations = {
                  summary = "Proxmox node {{ $labels.id }} is offline"
                }
              },
              {
                # Only guests set to start on boot: templates and guests that
                # are deliberately kept off would otherwise alert forever.
                alert  = "ProxmoxGuestStopped"
                expr   = "(max by (id) (pve_up{id=~\"(qemu|lxc)/.*\"}) == 0 and on(id) max by (id) (pve_onboot_status) == 1) * on (id) group_left (name) max by (id, name) (pve_guest_info)"
                for    = "10m"
                labels = { severity = "warning" }
                annotations = {
                  summary = "{{ $labels.name }} ({{ $labels.id }}) has been stopped for 10m"
                }
              },
              {
                alert  = "ProxmoxStorageFillingUp"
                expr   = "max by (id) (pve_disk_usage_bytes{id=~\"storage/.*\"}) / max by (id) (pve_disk_size_bytes{id=~\"storage/.*\"}) > 0.85"
                for    = "15m"
                labels = { severity = "warning" }
                annotations = {
                  summary = "Proxmox storage {{ $labels.id }} is over 85% full"
                }
              },
              {
                alert  = "ProxmoxNodeMemoryHigh"
                expr   = "max by (id) (pve_memory_usage_bytes{id=~\"node/.*\"}) / max by (id) (pve_memory_size_bytes{id=~\"node/.*\"}) > 0.9"
                for    = "15m"
                labels = { severity = "warning" }
                annotations = {
                  summary = "Proxmox node {{ $labels.id }} has used over 90% of its memory for 15m"
                }
              },
              {
                # LXC only: Proxmox reports a VM's memory from outside the guest,
                # where page cache counts as used, so healthy VMs sit near 100%.
                alert  = "ProxmoxContainerMemoryHigh"
                expr   = "(max by (id) (pve_memory_usage_bytes{id=~\"lxc/.*\"}) / max by (id) (pve_memory_size_bytes{id=~\"lxc/.*\"}) > 0.95) * on (id) group_left (name) max by (id, name) (pve_guest_info)"
                for    = "15m"
                labels = { severity = "warning" }
                annotations = {
                  summary = "{{ $labels.name }} ({{ $labels.id }}) has used over 95% of its memory for 15m"
                }
              }
            ]
          },
          {
            # Every node exporter target: k3s nodes and the node-vms job. Do not
            # add LXCs to node-vms: lxcfs does not virtualize /proc/pressure by
            # default, so they would report the Proxmox host's memory pressure.
            name = "node-memory"
            rules = [
              {
                # Swap traffic alone is harmless when idle memory moves out, so
                # this measures time tasks lose waiting for memory (PSI). Over
                # 17 days on rocky, 10% matched only the two worst stalls;
                # every other spike stayed under 9%.
                alert  = "NodeMemoryPressure"
                expr   = "rate(node_pressure_memory_waiting_seconds_total[10m]) * on (instance) group_left (nodename) node_uname_info > 0.1"
                for    = "5m"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "{{ $labels.nodename }} is short on memory"
                  description = "Processes on {{ $labels.nodename }} spent {{ $value | humanizePercentage }} of the last 10m waiting for memory."
                }
              }
            ]
          },
          {
            # The chart's disk and service alerts only look at the k3s nodes.
            name = "node-vms"
            rules = [
              {
                alert  = "VmDiskFillingUp"
                expr   = "(1 - node_filesystem_avail_bytes{job=\"node-vms\",fstype!~\"tmpfs|ramfs|vfat\"} / node_filesystem_size_bytes) * on (instance) group_left (nodename) node_uname_info > 0.85"
                for    = "30m"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "The disk of {{ $labels.nodename }} is filling up"
                  description = "{{ $labels.mountpoint }} is {{ $value | humanizePercentage }} full."
                }
              },
              # Every failure counts, also one that fixes itself. A service that
              # proves noisy gets an exception by name here, not a higher limit
              # for all of them. The 10m window keeps one that fails on every run
              # of its timer a single alert.
              {
                alert  = "VmServiceFailed"
                expr   = "(max_over_time(node_systemd_unit_state{job=\"node-vms\",state=\"failed\"}[10m]) == 1) * on (instance) group_left (nodename) node_uname_info"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "{{ $labels.name }} failed on {{ $labels.nodename }}"
                  description = "journalctl -u {{ $labels.name }} shows why (add --user for the login user's services)."
                }
              },
              {
                # Restart=always without a start limit never reaches `failed`.
                alert  = "VmServiceRestarted"
                expr   = "(increase(node_systemd_service_restart_total{job=\"node-vms\"}[10m]) > 0) * on (instance) group_left (nodename) node_uname_info"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "{{ $labels.name }} stopped on {{ $labels.nodename }} and was restarted"
                  description = "systemd restarted it {{ $value | printf \"%.0f\" }} times in the last 10m."
                }
              },
              {
                alert  = "VmCoreDump"
                expr   = "(time() - node_coredump_last_time_seconds{job=\"node-vms\"} < 600) * on (instance) group_left (nodename) node_uname_info"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "{{ $labels.exe }} crashed on {{ $labels.nodename }}"
                  description = "It dumped core: coredumpctl info {{ $labels.exe }}"
                }
              }
            ]
          },
          {
            name = "app-crashes"
            rules = [
              {
                # The chart's KubePodCrashLooping only fires when it keeps
                # crashing. A node that rebooted leaves the reason Unknown.
                alert  = "AppCrashed"
                expr   = "(max by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total[10m])) > 0) * on (namespace, pod, container) group_left (reason) max by (namespace, pod, container, reason) (kube_pod_container_status_last_terminated_reason{reason!~\"Unknown|Completed\"} == 1)"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "{{ $labels.container }} in {{ $labels.namespace }} crashed and was restarted"
                  description = "Reason: {{ $labels.reason }}. kubectl -n {{ $labels.namespace }} logs {{ $labels.pod }} -c {{ $labels.container }} --previous"
                }
              }
            ]
          },
          {
            name = "notifications"
            rules = [
              {
                alert  = "NotificationsFailing"
                expr   = "sum by (integration) (rate(alertmanager_notifications_failed_total[15m])) / sum by (integration) (rate(alertmanager_notifications_total[15m])) > 0.5"
                for    = "15m"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "Alertmanager cannot deliver to {{ $labels.integration }}"
                  description = "{{ $value | humanizePercentage }} of the notifications failed for 15m. discord is the alert channel, webhook the watchdog ping."
                }
              }
            ]
          },
          {
            # 10-postgres. A copy that is missing because its node is off is ProxmoxNodeDown's.
            name = "postgres-cluster"
            rules = [
              {
                alert  = "PostgresClusterDown"
                expr   = "absent(cnpg_pg_replication_in_recovery{namespace=\"postgres\"} == 0)"
                for    = "5m"
                labels = { severity = "critical" }
                annotations = {
                  summary     = "The Postgres cluster has no primary"
                  description = "No copy accepts writes for 5 minutes, so apps cannot reach their database."
                }
              },
              {
                alert  = "PostgresClusterReplicaBehind"
                expr   = "cnpg_pg_replication_lag{namespace=\"postgres\"} > 300 or cnpg_pg_replication_in_recovery{namespace=\"postgres\"} > cnpg_pg_replication_is_wal_receiver_up{namespace=\"postgres\"}"
                for    = "15m"
                labels = { severity = "warning" }
                annotations = {
                  summary     = "Postgres copy {{ $labels.pod }} does not follow the primary"
                  description = "It would lose data as the next primary. A copy that was off for long first catches up from the backups."
                }
              },
              # Kept while archiving fails, whatever max_wal_size says.
              {
                alert  = "PostgresClusterArchiveFailing"
                expr   = "cnpg_pg_stat_archiver_last_failed_time{namespace=\"postgres\"} > cnpg_pg_stat_archiver_last_archived_time{namespace=\"postgres\"} and on (pod) cnpg_pg_replication_in_recovery{namespace=\"postgres\"} == 0"
                for    = "15m"
                labels = { severity = "critical" }
                annotations = {
                  summary     = "Postgres cannot copy its changes to the backup bucket"
                  description = "WAL piles up on the root disk of {{ $labels.pod }}'s node until it is full. Check the bucket and its key."
                }
              },
              {
                alert  = "PostgresClusterBackupOld"
                expr   = "time() - max(barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace=\"postgres\"}) > 2 * 86400"
                for    = "1h"
                labels = { severity = "critical" }
                annotations = {
                  summary     = "No backup of the Postgres cluster for over 2 days"
                  description = "kubectl -n postgres get backups shows the error."
                }
              }
            ]
          },
          {
            name = "blackbox"
            rules = [
              {
                alert  = "SiteDown"
                expr   = "probe_success == 0"
                for    = "5m"
                labels = { severity = "critical" }
                annotations = {
                  summary     = "{{ $labels.instance }} is not responding"
                  description = "The HTTP probe has failed for 5 minutes."
                }
              },
              {
                # Normally under 0.1s. The probe gives up after 5s, which is SiteDown.
                alert  = "SiteSlow"
                expr   = "probe_duration_seconds > 1"
                for    = "5m"
                labels = { severity = "warning" }
                annotations = {
                  summary = "{{ $labels.instance }} takes over 1s to respond"
                }
              },
              {
                # Checks the certificate actually being served, not the one
                # cert-manager believes it issued.
                alert  = "CertificateExpiringSoon"
                expr   = "(probe_ssl_earliest_cert_expiry - time()) / 86400 < 14"
                for    = "1h"
                labels = { severity = "warning" }
                annotations = {
                  summary = "TLS certificate for {{ $labels.instance }} expires in under 14 days"
                }
              }
            ]
          }
        ]
      }
    }

    prometheus = {
      prometheusSpec = {
        retention     = var.prometheus_retention
        retentionSize = var.prometheus_retention_size
        additionalScrapeConfigsSecret = {
          enabled = true
          name    = kubernetes_secret.additional_scrape_configs.metadata[0].name
          key     = "prometheus-additional.yaml"
        }

        # Pick up rules and monitors from every namespace, not only ones
        # carrying this release's label.
        ruleSelectorNilUsesHelmValues           = false
        serviceMonitorSelectorNilUsesHelmValues = false
        podMonitorSelectorNilUsesHelmValues     = false
        probeSelectorNilUsesHelmValues          = false

        resources = {
          requests = { cpu = "100m", memory = var.prometheus_memory_request }
          limits   = { memory = var.prometheus_memory_limit }
        }

        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = var.storage_class
              accessModes      = ["ReadWriteOnce"]
              resources = {
                requests = { storage = var.prometheus_storage_size }
              }
            }
          }
        }
      }
    }

    alertmanager = {
      alertmanagerSpec = {
        secrets = [kubernetes_secret.alertmanager_urls.metadata[0].name]

        resources = {
          requests = { cpu = "10m", memory = "64Mi" }
          limits   = { memory = "128Mi" }
        }

        storage = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = var.storage_class
              accessModes      = ["ReadWriteOnce"]
              resources = {
                requests = { storage = "2Gi" }
              }
            }
          }
        }
      }

      config = {
        route = {
          group_by        = ["alertname", "namespace"]
          group_wait      = "30s"
          group_interval  = "5m"
          repeat_interval = "4h"
          # Anything not matched below (info-level noise such as
          # CPUThrottlingHigh or InfoInhibitor) is dropped.
          receiver = "null"

          routes = [
            # Watchdog always fires by design and must never reach Discord.
            # Without a ping URL its receiver has no integrations and drops it.
            {
              receiver        = "watchdog"
              matchers        = ["alertname = Watchdog"]
              group_wait      = "0s"
              group_interval  = "1m"
              repeat_interval = "1m"
            },
            {
              receiver = "discord"
              matchers = ["severity =~ \"warning|critical\""]
              # One Discord message per alert, like HetrixTools.
              group_by = ["..."]
            }
          ]
        }

        inhibit_rules = [
          {
            source_matchers = ["severity = critical"]
            target_matchers = ["severity = warning"]
            equal           = ["alertname", "namespace"]
          }
        ]

        receivers = [
          {
            name = "discord"
            discord_configs = [
              {
                webhook_url_file = "${local.alertmanager_secrets_dir}/discord-webhook-url"
                send_resolved    = true
                # Short message instead of the default dump of every label
                # and annotation. Discord's embed colour already shows
                # firing/resolved; content pings outside the embed.
                content = local.discord_mention
                title   = "{{ .CommonLabels.alertname }}{{ if eq .Status \"resolved\" }} - Resolved{{ end }}"
                message = <<-EOT
                  {{ range .Alerts }}{{ or .Annotations.summary .Annotations.description }}
                  {{ if eq .Status "firing" }}{{ if .Annotations.summary }}{{ .Annotations.description }}{{ end }}{{ else }}Downtime: {{ printf "%.0f" (.EndsAt.Sub .StartsAt).Minutes }} min{{ end }}
                  {{ end }}
                EOT
              }
            ]
          },
          merge(
            { name = "watchdog" },
            local.watchdog_enabled ? {
              webhook_configs = [
                {
                  url_file      = "${local.alertmanager_secrets_dir}/watchdog-ping-url"
                  send_resolved = false
                }
              ]
            } : {},
          ),
          { name = "null" }
        ]
      }
    }

    grafana = {
      adminPassword = var.grafana_admin_password

      ingress = { enabled = false }

      # LAN-only: its own MetalLB address, which the router does not forward.
      # 11-reverse-proxy serves it as https://${var.grafana_hostname}.
      service = {
        type           = "LoadBalancer"
        loadBalancerIP = var.grafana_load_balancer_ip
      }

      "grafana.ini" = {
        server = {
          root_url = "https://${var.grafana_hostname}/"
        }
        analytics = {
          reporting_enabled = false
          check_for_updates = false
        }
        # Alerts run through Prometheus and Alertmanager.
        unified_alerting = { enabled = false }
        # Unused apps Grafana preinstalls; each loads on start-up and login.
        # Not preinstall_disabled: Grafana 13 preinstalls the Prometheus
        # datasource too.
        plugins = {
          disable_plugins = join(",", [
            "grafana-advisor-app",
            "grafana-exploretraces-app",
            "grafana-lokiexplore-app",
            "grafana-metricsdrilldown-app",
            "grafana-pyroscope-app",
          ])
        }
      }

      # Load dashboards and datasources once at start-up instead of two
      # watching sidecars (~155Mi). A new grafana_dashboard ConfigMap outside
      # this release needs a Grafana restart.
      sidecar = {
        dashboards = {
          initDashboards = true
          watchMethod    = "LIST"
          skipReload     = true
        }
        datasources = {
          initDatasources = true
          watchMethod     = "LIST"
          skipReload      = true
        }
      }

      persistence = {
        enabled          = true
        size             = "2Gi"
        storageClassName = var.storage_class
      }

      # Grafana 13 was OOMKilled at a 256Mi limit, reliably on login, and at
      # 512Mi. It uses ~350Mi RSS when idle.
      resources = {
        requests = { cpu = "50m", memory = "384Mi" }
        limits   = { memory = "768Mi" }
      }

      dashboardProviders = {
        "dashboardproviders.yaml" = {
          apiVersion = 1
          providers = [
            {
              name            = "default"
              orgId           = 1
              folder          = ""
              type            = "file"
              disableDeletion = false
              editable        = true
              options         = { path = "/var/lib/grafana/dashboards/default" }
            }
          ]
        }
      }

      dashboards = {
        default = {
          # Vendored from grafana.com 10347 rev 5: node panels labelled per node,
          # plus real memory inside node-exporter VMs next to Proxmox's view.
          proxmox = {
            json = file("${path.module}/dashboards/proxmox.json")
          }
          blackbox = {
            gnetId     = 7587
            revision   = 3
            datasource = "Prometheus"
          }
          kubernetes = {
            gnetId     = 15757
            revision   = 43
            datasource = "Prometheus"
          }
          "memory-pressure" = {
            json = file("${path.module}/dashboards/memory-pressure.json")
          }
        }
      }
    }
  })]

  depends_on = [
    kubernetes_secret.additional_scrape_configs,
    kubernetes_secret.alertmanager_urls,
    kubernetes_service.pve_exporter,
    helm_release.blackbox_exporter,
  ]
}
