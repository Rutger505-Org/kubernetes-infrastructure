variable "domain" {
  description = "Every <name>.<domain> below is served here. AdGuard Home answers these names with load_balancer_ip (homelab-infrastructure, internal-dns)"
  type        = string
  default     = "homelab.rutgerpronk.com"
}

variable "load_balancer_ip" {
  description = "MetalLB address, only for the LAN and the tailnet. The router must not forward to it. Rutger505/workstation recognises the home network by it"
  type        = string
  default     = "192.168.178.207"
}

variable "routes" {
  description = "Services by name. A service on another machine sees the address of a k3s node: its firewall must allow those"
  type = map(object({
    upstream     = string
    insecure_tls = optional(bool, false)
  }))
  default = {
    adguard         = { upstream = "http://192.168.178.205:80" }
    adguard-2       = { upstream = "http://192.168.178.206:80" }
    finance         = { upstream = "http://finance-service.finance-production.svc.cluster.local:80" }
    grafana         = { upstream = "http://kube-prometheus-stack-grafana.monitoring.svc.cluster.local:80" }
    home-assistant  = { upstream = "http://192.168.178.215:8123" }
    music           = { upstream = "http://gateway.music-production.svc.cluster.local:80" }
    proxmox-klaas   = { upstream = "https://192.168.178.198:8006", insecure_tls = true }
    proxmox-lade    = { upstream = "https://192.168.178.200:8006", insecure_tls = true }
    proxmox-prodesk = { upstream = "https://192.168.178.199:8006", insecure_tls = true }
    seaweedfs       = { upstream = "http://192.168.178.214:23646" }
    t3-code         = { upstream = "http://192.168.178.218:3773" }
    t3-code-temp    = { upstream = "http://192.168.178.219:3773" }
  }
}

variable "cert_email" {
  description = "Address Let's Encrypt warns about expiring certificates"
  type        = string
}

variable "cloudflare_api_token" {
  description = "Cloudflare token that may edit the DNS of rutgerpronk.com, for the certificate"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.cloudflare_api_token) > 0
    error_message = "cloudflare_api_token must be set (CI secret CLOUDFLARE_API_TOKEN)."
  }
}

variable "image" {
  description = "Caddy image"
  type        = string
  default     = "caddy:2.11.9"
}

variable "memory_limit" {
  description = "Memory limit of Caddy"
  type        = string
  default     = "128Mi"
}
