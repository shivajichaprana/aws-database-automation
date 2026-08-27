output "cluster_identifier" {
  description = "Cluster identifier."
  value       = aws_rds_cluster.this.cluster_identifier
}

output "cluster_arn" {
  description = "Cluster ARN."
  value       = aws_rds_cluster.this.arn
}

output "cluster_resource_id" {
  description = <<-EOT
    Immutable cluster resource id. This is what an IAM policy names when granting
    rds-db:connect, so a policy written against it survives the cluster being
    renamed.
  EOT
  value       = aws_rds_cluster.this.cluster_resource_id
}

output "writer_endpoint" {
  description = "Endpoint that always resolves to the current writer, including after a failover."
  value       = aws_rds_cluster.this.endpoint
}

output "reader_endpoint" {
  description = "Endpoint that load-balances across the readers. Empty until at least one reader exists."
  value       = aws_rds_cluster.this.reader_endpoint
}

output "port" {
  description = "Port the cluster listens on."
  value       = aws_rds_cluster.this.port
}

output "engine_version_actual" {
  description = "Engine version actually running, which is more specific than the configured value when only a major version was pinned."
  value       = aws_rds_cluster.this.engine_version_actual
}

output "database_name" {
  description = "Initial database name, or null if none was created."
  value       = aws_rds_cluster.this.database_name
}

output "master_user_secret_arn" {
  description = <<-EOT
    ARN of the Secrets Manager secret RDS created and owns for the master user.
    The ARN is the only part of the credential this configuration ever handles;
    the value is read at runtime by whatever is entitled to it.
  EOT
  value       = one(aws_rds_cluster.this.master_user_secret).secret_arn
}

output "security_group_id" {
  description = "Security group guarding the database port. Reference it from a client's egress rules."
  value       = aws_security_group.this.id
}

output "subnet_group_name" {
  description = "DB subnet group name."
  value       = aws_db_subnet_group.this.name
}

output "kms_key_arn" {
  description = "Key encrypting storage, the master user secret and Performance Insights. Null when the AWS-managed RDS key is in use."
  value       = local.key_arn
}

output "cluster_parameter_group_name" {
  description = "Cluster parameter group carrying the enforced settings."
  value       = aws_rds_cluster_parameter_group.this.name
}

output "instance_parameter_group_name" {
  description = "Instance parameter group attached to every member."
  value       = aws_db_parameter_group.this.name
}

output "monitoring_role_arn" {
  description = "Enhanced Monitoring role, or null when monitoring is disabled."
  value       = local.monitoring_role_arn
}

output "instance_identifiers" {
  description = "Member identifiers, keyed by the name given in instances."
  value       = { for k, v in aws_rds_cluster_instance.this : k => v.identifier }
}

output "instance_endpoints" {
  description = "Per-member endpoints, keyed by the name given in instances. Prefer the writer or reader endpoint for application traffic."
  value       = { for k, v in aws_rds_cluster_instance.this : k => v.endpoint }
}
