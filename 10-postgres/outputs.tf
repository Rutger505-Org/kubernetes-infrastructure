output "host" {
  description = "Address apps connect to, always the current primary"
  value       = "${local.name}-rw.${kubernetes_namespace.postgres.metadata[0].name}.svc.cluster.local"
}
