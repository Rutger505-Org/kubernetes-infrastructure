# 11-reverse-proxy

Caddy for `https://<name>.homelab.rutgerpronk.com`: LAN and tailnet only, on its own MetalLB address `192.168.178.207`. One pod without storage, so it moves to another node by itself.

- **Add a service**: an entry in `routes` (`variables.tf`). No DNS change, and it shows up on <https://homelab.rutgerpronk.com>. In the cluster: `http://<service>.<namespace>.svc.cluster.local:<port>`. On another machine: its firewall must allow the k3s nodes, that is the address it sees.
- **Names**: AdGuard Home answers `*.homelab.rutgerpronk.com` with this address (homelab-infrastructure, `internal-dns/`). `Rutger505/workstation` recognises the home network by it: changing it needs an update there first.
- **Never behind Traefik and never port-forwarded**: Traefik is what the router forwards the internet to, and finance has no login.
- **Certificate**: a wildcard from Let's Encrypt through cert-manager, DNS challenge with the secret `CLOUDFLARE_API_TOKEN` (may edit the DNS of `rutgerpronk.com`). Caddy reads it only when it loads its config, so `reload-on-renewal` reloads it after a renewal.
- **Kubernetes down**: these names are down too. Go straight to Proxmox: `https://192.168.178.198:8006`, `.199`, `.200`.
