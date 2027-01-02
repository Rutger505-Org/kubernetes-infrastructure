# 7-monitoring

Prometheus stack in `monitoring`, alerting to Discord: kube-prometheus-stack, Grafana LAN-only on MetalLB `grafana_load_balancer_ip` (`.231`, not port-forwarded) behind homelab Caddy as `grafana.homelab.rutgerpronk.com` (admin password, self-probed on its Service), blackbox probes of `probe_targets` (down, slow, TLS expiring within 14 days), and pve-exporter (read-only Proxmox token). The Proxmox dashboard (vendored grafana.com 10347) adds real used %, reclaimable cache and PSI memory pressure per node-exporter VM to its summary table, plus per-VM used/cache/free graphs (Proxmox counts guest page cache as used). The Memory pressure dashboard shows real MemAvailable, page cache, PSI, page faults and OOM kills for k3s nodes and node-exporter VMs; Kubernetes panels compare container working set with limits.

Prometheus can't report its own cluster going down; HetrixTools checks `rutgerpronk.com` externally. `watchdog_ping_url` is a HetrixTools Cron Job heartbeat ("Homelab AlertManager", timeout + grace 5 min each): the always-firing Watchdog alert POSTs to it every minute, so it goes DOWN when Prometheus or Alertmanager stops.

CI config: secrets `DISCORD_WEBHOOK_URL`, `GRAFANA_ADMIN_PASSWORD`, `PROXMOX_TOKEN_VALUE`, `WATCHDOG_PING_URL`.

Proxmox token, once on a node (value is shown once → `PROXMOX_TOKEN_VALUE`):

```bash
pveum user add prometheus@pve --comment "Prometheus monitoring (read-only)"
pveum acl modify / --users prometheus@pve --roles PVEAuditor
pveum user token add prometheus@pve monitoring --privsep 0
```

Alerts: only `warning` and `critical` reach Discord, one Discord message per alert (title `<alert>` or `<alert> - Resolved`, pings CI var `DISCORD_USER_ID` if set), repeated every 4 h while firing. Grafana alerting is off. Grafana loads dashboards and datasources only at start-up, so a new `grafana_dashboard` ConfigMap needs a Grafana restart. `ProxmoxGuestStopped` only covers guests with "Start at boot". Memory alerts cover Proxmox nodes (>90%) and LXC containers (>95%). `NodeMemoryPressure` covers every node exporter (k3s nodes, `node-vms`): tasks waiting for memory >10% of the time over 10m, for 5m (PSI, see the Memory pressure dashboard). Swapping is deliberately not alerted on, neither traffic nor swap in use: the kernel moves idle pages out while plenty of memory is available, and that needs no action. LXCs stay out of `node-vms`: lxcfs doesn't virtualize `/proc/pressure` by default, so they'd report the Proxmox host's pressure. Proxmox hosts themselves run no node exporter, so their pressure isn't alerted on. `NodeMemoryHighUtilization` (>90%) stays on: it counts reclaimable cache as free, so it warns before pressure starts. `VmDiskFillingUp` (>85%), `VmServiceFailed` and `VmServiceRestarted` cover `node-vms`, `VmCoreDump` only rocky. `AppCrashed` covers containers in k3s, except restarts by a node reboot. All fire on the first failure; a noisy service gets an exception by name. rocky has a second exporter on port 9101 for the services of its login user, such as T3 Code.
