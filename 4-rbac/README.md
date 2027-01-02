# 4-rbac

Users of the cluster. The user is the CN of a client certificate:

- `readonly`: debugging (`readonly.kubeconfig`). The `log-reader` ClusterRole grants `get/list/watch` on pods, logs, events, workloads, services, namespaces and PVCs in all namespaces, plus node/pod metrics and `get` proxy access to the Prometheus Service. No `secrets` or `configmaps`.
- `github-actions`: every deploy, cluster-admin. Its kubeconfig is the org secret `KUBECONFIG`.

The certificates are signed by the k3s client CA. homelab-infrastructure restores the same CAs on every rebuild (`K3S_CA_BUNDLE`), so a kubeconfig survives a reinstall; a service account token would not. They last 10 years and nothing renews them: `KubeClientCertificateExpiration` warns 7 days ahead, but only while the certificate is being used.

## Creating a kubeconfig

By hand, never in CI (the client CA key stays on k3s-1, this repo is public). Needs SSH to k3s-1.

```bash
user=github-actions   # or readonly
server=debian@192.168.178.201
tls=/var/lib/rancher/k3s/server/tls
umask 077 && cd "$(mktemp -d)"

openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -subj "/CN=$user" -addext extendedKeyUsage=clientAuth \
  -keyout user.key -out user.csr

scp user.csr "$server":
ssh -t "$server" "sudo openssl x509 -req -in user.csr -out user.crt \
  -CA $tls/client-ca.crt -CAkey $tls/client-ca.key \
  -set_serial 0x$(openssl rand -hex 16) -days 3650 -copy_extensions copyall \
  && sudo cp $tls/server-ca.crt . && sudo chmod 644 user.crt server-ca.crt"
scp "$server":{user.crt,server-ca.crt} .
ssh "$server" rm -f user.csr user.crt server-ca.crt

export KUBECONFIG="$PWD/$user.kubeconfig"
kubectl config set-cluster homelab --server https://192.168.178.204:6443 \
  --certificate-authority server-ca.crt --embed-certs
kubectl config set-credentials "$user" --client-certificate user.crt \
  --client-key user.key --embed-certs
kubectl config set-context "$user" --cluster homelab --user "$user"
kubectl config use-context "$user"

kubectl auth whoami           # Username: the user
kubectl auth can-i '*' '*'    # github-actions: yes, readonly: no
```

`github-actions`: paste the file into the org secret `KUBECONFIG` (organization settings > Secrets > Actions; the web form keeps which repos may use it), run the `Deployments` workflow, then delete the directory.

## Revoking

Client certificates can't be revoked. Rename the user in the ClusterRoleBinding (and the CN above), deploy, and issue new kubeconfigs; the old certificate then has no rights. For `github-actions`: add the binding for the new name first and replace the secret before removing the old one, or CI locks itself out.
