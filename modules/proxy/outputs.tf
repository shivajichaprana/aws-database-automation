output "proxy_name" {
  description = "Proxy name."
  value       = aws_db_proxy.this.name
}

output "proxy_arn" {
  description = "Proxy ARN."
  value       = aws_db_proxy.this.arn
}

output "proxy_endpoint" {
  description = "Read/write endpoint clients connect to instead of the cluster."
  value       = aws_db_proxy.this.endpoint
}

output "proxy_resource_id" {
  description = <<-EOT
    Immutable proxy resource id. This is what an IAM policy names when granting
    rds-db:connect through the proxy — the cluster's resource id grants a direct
    connection instead, which a proxied client never makes.
  EOT
  value       = local.proxy_resource_id
}

output "additional_endpoints" {
  description = "Extra endpoint hostnames, keyed by endpoint name."
  value       = { for k, v in aws_db_proxy_endpoint.additional : k => v.endpoint }
}

output "additional_endpoint_target_roles" {
  description = "Whether each extra endpoint routes to readers or to the writer, keyed by endpoint name."
  value       = { for k, v in aws_db_proxy_endpoint.additional : k => v.target_role }
}

output "security_group_id" {
  description = "Security group in front of the proxy. Clients reference it from their egress rules."
  value       = aws_security_group.this.id
}

output "role_arn" {
  description = "Role the proxy assumes to read its secrets."
  value       = local.role_arn
}

output "secret_arns" {
  description = "Secret backing each user, keyed by the name given in database_users, whether created here or supplied."
  value       = local.secret_arns
}

output "managed_secret_arns" {
  description = "Only the secrets this module created. These are written without a password and depend on rotation to hold a usable one."
  value       = { for k, v in aws_secretsmanager_secret.user : k => v.arn }
}

output "rotation_enabled_users" {
  description = "Users whose secret has a rotation schedule attached."
  value       = sort(keys(aws_secretsmanager_secret_rotation.user))
}

output "users_without_rotation" {
  description = <<-EOT
    Users whose credential nothing rotates. Surfaced rather than left implicit:
    a credential with no rotation is a credential someone has to remember, and
    the point of listing it is that it can be asserted on.
  EOT
  value       = local.users_without_rotation
}

output "iam_auth_resource_arns" {
  description = "The rds-db:connect resource ARN for each user requiring an IAM token, keyed by the name given in database_users."
  value       = local.iam_auth_resource_arns
}

output "iam_auth_policy_arn" {
  description = "Managed policy granting rds-db:connect through this proxy, or null when none was created. It is attached to nothing by default."
  value       = one(aws_iam_policy.connect[*].arn)
}

output "port" {
  description = "Port the proxy listens on, which is the port of the cluster behind it."
  value       = local.port
}
