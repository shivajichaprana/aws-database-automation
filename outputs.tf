output "cluster_identifier" {
  description = "Cluster identifier."
  value       = module.aurora.cluster_identifier
}

output "cluster_arn" {
  description = "Cluster ARN."
  value       = module.aurora.cluster_arn
}

output "cluster_resource_id" {
  description = "Immutable cluster resource id, used when granting rds-db:connect."
  value       = module.aurora.cluster_resource_id
}

output "writer_endpoint" {
  description = "Endpoint that always resolves to the current writer."
  value       = module.aurora.writer_endpoint
}

output "reader_endpoint" {
  description = "Endpoint that load-balances across the readers."
  value       = module.aurora.reader_endpoint
}

output "port" {
  description = "Port the cluster listens on."
  value       = module.aurora.port
}

output "engine_version_actual" {
  description = "Engine version actually running."
  value       = module.aurora.engine_version_actual
}

output "master_user_secret_arn" {
  description = "ARN of the RDS-managed Secrets Manager secret holding the master credential."
  value       = module.aurora.master_user_secret_arn
}

output "database_security_group_id" {
  description = "Security group guarding the database port."
  value       = module.aurora.security_group_id
}

output "database_kms_key_arn" {
  description = "Key encrypting storage, the master user secret and Performance Insights."
  value       = module.aurora.kms_key_arn
}

output "instance_identifiers" {
  description = "Member identifiers, keyed by the name given in instances."
  value       = module.aurora.instance_identifiers
}

output "instance_endpoints" {
  description = "Per-member endpoints, keyed by the name given in instances."
  value       = module.aurora.instance_endpoints
}

output "proxy_endpoint" {
  description = "Proxy endpoint clients connect to instead of the cluster, or null when no proxy is deployed."
  value       = one(module.proxy[*].proxy_endpoint)
}

output "proxy_arn" {
  description = "Proxy ARN, or null when no proxy is deployed."
  value       = one(module.proxy[*].proxy_arn)
}

output "proxy_resource_id" {
  description = "Immutable proxy resource id, used when granting rds-db:connect through the proxy rather than directly to the cluster."
  value       = one(module.proxy[*].proxy_resource_id)
}

output "proxy_security_group_id" {
  description = "Security group in front of the proxy. Clients reference it from their egress rules."
  value       = one(module.proxy[*].security_group_id)
}

output "proxy_additional_endpoints" {
  description = "Extra proxy endpoint hostnames, keyed by endpoint name."
  value       = one(module.proxy[*].additional_endpoints)
}

output "proxy_secret_arns" {
  description = "Secret backing each proxied user, keyed by the name given in database_users."
  value       = one(module.proxy[*].secret_arns)
}

output "proxy_iam_auth_policy_arn" {
  description = "Managed policy granting rds-db:connect through the proxy. Attached to nothing by default."
  value       = one(module.proxy[*].iam_auth_policy_arn)
}

output "proxy_users_without_rotation" {
  description = "Proxied users whose credential nothing rotates."
  value       = one(module.proxy[*].users_without_rotation)
}
