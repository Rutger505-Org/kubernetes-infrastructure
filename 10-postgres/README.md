# 10-postgres

One PostgreSQL cluster (CloudNativePG, operator in `9-postgres-operator`) for all apps: a primary and two copies, each on its own node. Apps then need no volume and can run anywhere.

- **Address**: `postgres-rw.postgres.svc.cluster.local:5432`, always the primary. Only inside the cluster.
- **Node lost**: a copy takes over by itself, in about 1.5 minutes (tested), without losing a confirmed write. Apps must reconnect.
- **Node off for long** (over 1 GB of changes): it catches up from the backups.
- **Backups**: every change within 5 minutes plus a daily full backup, kept 30 days, any moment in between can be restored. In a bucket outside the house: `POSTGRES_BACKUP_ENDPOINT`, `POSTGRES_BACKUP_BUCKET` (variables), `POSTGRES_BACKUP_ACCESS_KEY_ID`, `POSTGRES_BACKUP_SECRET_ACCESS_KEY` (secrets, read and write on that bucket only).
- **Alerts**: group `postgres` in `7-monitoring`.

`prevent_destroy` is on the namespace and the cluster: deleting either deletes the volumes. The backups stay.

## Restore

Always into a new cluster next to the old one, needs an admin kubeconfig:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: postgres-restore
  namespace: postgres
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie   # same major version as the backup
  storage: { storageClass: local-path, size: 5Gi }
  bootstrap:
    recovery:
      source: old
      # recoveryTarget: { targetTime: "2026-12-29 10:00:00+01" }   # leave out for the latest
  externalClusters:
    - name: old
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: { barmanObjectName: backups, serverName: postgres }
```

Check the data in `postgres-restore-1`, then `pg_dump` what you need into the running cluster, and delete `postgres-restore`.

The whole Kubernetes cluster lost: the new `postgres` cluster needs this `bootstrap` too, and a new `serverName` parameter under `plugins`: it refuses to archive into a folder that already has another cluster's backups.

## Upgrades

- Operator, plugin (`9-postgres-operator/variables.tf`) and minor versions (`image`): with all nodes up. The plugin stops both its pods first, so with a node off its update waits for that node.
- Major version: read the CloudNativePG docs first, the cluster is down during it.
