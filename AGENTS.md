# kubernetes-infrastructure

K3s cluster add-ons + the reusable app deploy workflow. This file = where and how to change things; README.md and `4-rbac`, `5-seaweedfs`, `7-monitoring`, `8-ntfy`, `10-postgres`, `11-reverse-proxy` READMEs = depth. Cluster/VM side (k3s, Traefik IP + HTTP/3, SeaweedFS VM, CA bundle) lives in Rutger505-Org/homelab-infrastructure.

## Commands

```bash
actionlint                                   # workflows
tofu fmt -check -recursive                   # all modules
cd 7-monitoring && tofu init -backend=false -input=false >/dev/null && tofu validate -no-color   # offline
kubectl --kubeconfig ~/.kube/readonly.kubeconfig get pods -A   # read-only, see Debugging
```

- PRs run no checks and no plan. On main the same three checks gate the apply: one failure and nothing is applied. Run them before merging.

## Map

One numbered dir per module, each a **standalone OpenTofu root**: backend `"kubernetes"` with its own `secret_suffix`, `config_path = "~/.kube/config"`. Gaps are removed modules (6 = Traefik, now homelab-infrastructure's k3s role).

- `0-cert-manager`: Helm chart + CRDs. `1-cluster-issuers`: Let's Encrypt issuers (`CERT_EMAIL`).
- `2-metallb`: Helm chart. `3-metallb-config`: address pool (`METALLB_IP_ADDRESSES`).
- `4-rbac`: client certificate users: `readonly` for agents, `github-actions` (cluster-admin) for CI. New kubeconfig: its README.
- `5-seaweedfs`: Service + EndpointSlice to the SeaweedFS VM (`SEAWEEDFS_IP`), IngressRoute for `CDN_HOSTNAME`. The storage itself runs on the VM.
- `7-monitoring/main.tf`:
  - `kubernetes_secret.alertmanager_urls`, `pve_exporter` (deployment + token secret), `helm_release.blackbox_exporter`.
  - `kubernetes_secret.additional_scrape_configs`: jobs `proxmox`, `blackbox-http`, `node-vms` (VM node exporters, targets hardcoded).
  - `helm_release.kube_prometheus_stack`: rule groups `proxmox`, `node-memory`, `node-vms`, `app-crashes`, `notifications`, `postgres-cluster`, `blackbox`; Alertmanager routes/receivers (Discord, watchdog, null); Grafana.
  - `variables.tf`: `probe_targets`, chart versions, storage/memory sizes. `dashboards/*.json`: Grafana dashboards.
- `8-ntfy`: push notices from GitHub webhooks to the updaters on Rutger's machines, `NTFY_HOSTNAME`; config, topics and token in its README.
- `9-postgres-operator`: CloudNativePG + its Barman Cloud backup plugin, each twice. `10-postgres`: the one Postgres cluster for all apps, a copy per node, backups on the SeaweedFS VM. Read its README before touching either.
- `11-reverse-proxy`: Caddy for `*.homelab.rutgerpronk.com`, LAN only. New LAN service = entry in its `routes`.
- `.github/workflows/deploy-infrastructure.yaml`: applies **every module in order on every push to main** (no path filter, so a docs-only merge also runs a full apply) + `workflow_dispatch`. First gates on actionlint, `tofu fmt` and `tofu validate` of every module.
- `.github/workflows/deployments.yaml`: reusable workflow the apps call; jobs `configure` (env, tag, hostname) → `build-docker-image` → `deploy-to-kubernetes` | `destroy-pr-environment`.
- `.github/actions/setup-kubernetes`: kubeconfig + tools; `with-post-step` is vendored (pyTooling).

## Data flow

- Module value: repo var/secret → `TF_VAR_*` in the module's workflow step → `variables.tf` → Helm values/resources.
- App deploy: app repo `ci.yaml` → `deployments.yaml@main` → image to Docker Hub → `DEPLOYMENT_*` vars/secrets to config/secrets → `tofu apply` of the app's own `deploy/` in workspace `production` or `pr-<N>`.
- Metrics: exporter/ServiceMonitor/scrape job → Prometheus → rule → Alertmanager → Discord. The always-firing watchdog alert pings an external monitor.

## Recipes

- **Alert**: rule in the matching group of `kube_prometheus_stack` (`7-monitoring/main.tf`); try the expression first (PromQL command under Debugging). Muting a stock alert: disable it in the chart values, as done for the overcommit alerts.
- **HTTP probe**: URL in `probe_targets`; must answer 2xx. Homelab names don't resolve on the nodes: use the IP.
- **VM metrics**: `ip:9100` in job `node-vms` + role `node_exporter` for that VM in homelab-infrastructure.
- **Other scrape target**: job in `additional_scrape_configs`.
- **Dashboard**: JSON in `7-monitoring/dashboards/`; an export from Grafana needs its `DS_PROMETHEUS` input resolved.
- **Chart bump**: pinned version in the module (`7-monitoring`: `variables.tf`). Versions: `curl -s https://<repo>/index.yaml`; read `values.yaml` from the tarball URL in the index (may be GitHub release assets).
- **Memory/retention**: `prometheus_*` variables; watch what fits on the nodes.
- **Wider read-only access**: `4-rbac/main.tf` + its README.
- **App deploy behaviour**: `deployments.yaml`. Every site uses `@main`: the merge changes all of them at once, so keep inputs backwards compatible and check one app run afterwards.
- **Add a module**:
  1. New `N-<service>/`: `main.tf`, `variables.tf`, `outputs.tf`, `README.md`. Copy the closest sibling; providers/backend verbatim, new `secret_suffix`.
  2. Step in `deploy-infrastructure.yaml` in module order, every variable as `TF_VAR_*`.
  3. Create repo vars/secrets **before merging**, else apply gets empty strings: `gh variable set NAME --body ...`; `printf '%s' <value> | gh secret set NAME`. A placeholder secret is fine if a mode doesn't read it.
  4. Validate against the cluster, not the green check.
- **Remove a module + its data** (apply-only CI: deleting the dir orphans releases, namespace, PVC):
  1. PR 1: switch the step to `tofu destroy -input=false -auto-approve`, keep dir + `TF_VAR_*`. State in the PR that PVC data is destroyed permanently.
  2. Merge. Steps run sequentially without `if: always()`: an earlier failing module **skips** the destroy (`gh run view <id>` shows `-`, not failure).
  3. Read the destroy log. `Destroy complete! Resources: 0 destroyed.` after a clean refresh = already gone. Confirm from the LAN (closed port).
  4. PR 2: delete dir + step; `grep -ri <service> README.md .github/` must be empty. Delete orphaned `<SERVICE>_*` vars/secrets.

## Rules

- Branch from `origin/main`, PR, squash-merge. **Merge = deploy.** No tags/releases.
- CI steps are inline bash+jq `run:` blocks, same style as `deployments.yaml`. No new `.mjs` or `actions/github-script`.
- Per-env values + secrets are variables, passed as `TF_VAR_*` from `vars.*`/`secrets.*` in the module's workflow step. Never hardcode test values.
- Pin Helm chart versions.
- Modules, scrape jobs or rule groups added/moved: update Map/Recipes here in the same PR.

## MetalLB IPs

- Pool `METALLB_IP_ADDRESSES` (repo var) = `192.168.178.230-250` and `.207`, `autoAssign = false`: a LoadBalancer Service without an explicit IP gets none.
- Pick by hand. Taken: `.207` reverse proxy (`11-reverse-proxy`), `.230` Traefik (homelab-infrastructure `k3s_traefik_ip`), `.231` Grafana (`7-monitoring` `grafana_load_balancer_ip`), `.233` relay LiveKit media (relay `deploy/main.tf`), `.234` finance (finance `deploy/main.tf`). `.235` is planned for music-library. Free: `.232`, `.236`+.
- IPs are claimed across repos; check the live cluster too: `kubectl get svc -A | grep LoadBalancer`.

## Debugging

- Read-only kubeconfig: `4-rbac` (README there). Covers pods, logs, events, deployments, replicasets, statefulsets, services, namespaces, PVCs, node/pod metrics, Prometheus service proxy. **Not** nodes, secrets, configmaps, deletes.
- PromQL without Grafana: `Q='up{job="node-vms"}'; kubectl --kubeconfig ~/.kube/readonly.kubeconfig get --raw "/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=$(jq -rn --arg q "$Q" '$q|@uri')" | jq -c '.data.result[]|[.metric,.value[1]]'`. Over time: `max_over_time(<expr>[7d:5m])`.
- Broken service: first prove what's deployed. `git fetch --all` (stale `origin/main` invents phantom bugs), check PR status and that the fix's deploy run succeeded. A fix often already exists.
- LAN probe: `timeout 5 bash -c 'cat </dev/null >/dev/tcp/<ip>/<port>' && echo OPEN`. Service IP also shows in its `IPAllocated` event.
- Timers/delays: make the delay a `TF_VAR_*` from a repo var, set short (2m), verify in logs, restore and redeploy.

## Pitfalls

- New fix branched from a squash-merged branch → CONFLICTING PR. Fix: `git rebase --onto origin/main HEAD~1`, force-push.
- Green apply ≠ pod changed. StatefulSet with `OnDelete` never replaces the pod; use `RollingUpdate` for CI-changed templates.
- `RollingUpdate` won't replace an unready (CrashLoopBackOff) pod: `kubectl get sts <name> -o jsonpath='{.status}'` shows `currentRevision ≠ updateRevision`, `availableReplicas 0`. Only fix: `kubectl -n <ns> delete pod <pod>` with an admin kubeconfig. Retrying the deploy doesn't help.
- Pending with `Insufficient memory`: lower `resources.requests`; node capacity isn't readable with the read-only kubeconfig.
- Aborting a running apply can leave a module's state lock held (workflow queues, never cancels).
