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

output "failover_drill_state_machine_arn" {
  description = "Drill state machine. Start an execution against it to run a drill outside the schedule."
  value       = one(module.failover_testing[*].state_machine_arn)
}

output "failover_drill_armed" {
  description = "Whether the drill will actually promote a reader, or run every step except the promotion."
  value       = one(module.failover_testing[*].armed)
}

output "failover_drill_function_name" {
  description = "Function performing the individual drill steps."
  value       = one(module.failover_testing[*].function_name)
}

output "failover_drill_alert_topic_arn" {
  description = "Topic carrying drill reports and alarm notifications."
  value       = one(module.failover_testing[*].alert_topic_arn)
}

output "failover_drill_metric_namespace" {
  description = "Namespace the drill publishes its measurements to."
  value       = one(module.failover_testing[*].metric_namespace)
}

output "failover_drill_alarm_names" {
  description = "Drill alarm names, keyed by the concern each one covers."
  value       = one(module.failover_testing[*].alarm_names)
}

output "failover_drill_poll_budget_seconds" {
  description = "How long the drill waits before calling a failover broken rather than slow."
  value       = one(module.failover_testing[*].poll_budget_seconds)
}

output "alert_topic_arn" {
  description = "Topic carrying alarm notifications, backup job events and drill reports."
  value       = local.alert_topic_arn
}

output "dashboard_name" {
  description = "Dashboard covering the cluster, its members, database load and backup jobs."
  value       = one(module.monitoring[*].dashboard_name)
}

output "dashboard_url" {
  description = "Console link to the dashboard."
  value       = one(module.monitoring[*].dashboard_url)
}

output "alarm_catalogue" {
  description = "Every alarm the monitoring module offers, with its scope, metric, effective threshold and whether it was created."
  value       = one(module.monitoring[*].alarm_catalogue)
}

output "alarms_not_created" {
  description = "Alarms that produced nothing, and why. An entry here is coverage this cluster does not have."
  value       = one(module.monitoring[*].alarms_not_created)
}

output "cluster_alarm_names" {
  description = "Cluster-scoped alarm names, keyed by catalogue entry."
  value       = one(module.monitoring[*].cluster_alarm_names)
}

output "instance_alarm_names" {
  description = "Instance-scoped alarm names, keyed by catalogue entry and member."
  value       = one(module.monitoring[*].instance_alarm_names)
}

output "backup_vault_name" {
  description = "Vault holding the recovery points that outlive the cluster."
  value       = one(module.backup[*].vault_name)
}

output "backup_vault_arn" {
  description = "Vault ARN."
  value       = one(module.backup[*].vault_arn)
}

output "backup_vault_kms_key_arn" {
  description = "Key the recovery points are encrypted with. Deleting it makes every recovery point in the vault unreadable."
  value       = one(module.backup[*].vault_kms_key_arn)
}

output "backup_vault_locked" {
  description = "Whether a retention lock is applied, and in which mode."
  value       = one(module.backup[*].vault_locked)
}

output "backup_plan_id" {
  description = "Backup plan id."
  value       = one(module.backup[*].plan_id)
}

output "backup_role_arn" {
  description = "Role AWS Backup assumes to run the jobs."
  value       = one(module.backup[*].backup_role_arn)
}

output "backup_rule_summary" {
  description = "What each backup rule does: when it runs, how long it keeps, and whether it feeds point-in-time restore."
  value       = one(module.backup[*].rule_summary)
}

output "backup_point_in_time_window_days" {
  description = "How far back a point-in-time restore reaches through the vault, independently of the cluster's own retention."
  value       = one(module.backup[*].point_in_time_window_days)
}

output "backup_notifications_configured" {
  description = "Whether AWS Backup publishes job events anywhere."
  value       = one(module.backup[*].notifications_configured)
}
