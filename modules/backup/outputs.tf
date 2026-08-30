output "vault_name" {
  description = "Vault holding the recovery points."
  value       = aws_backup_vault.this.name
}

output "vault_arn" {
  description = "Vault ARN."
  value       = aws_backup_vault.this.arn
}

output "vault_kms_key_arn" {
  description = "Key the recovery points are encrypted with. Deleting it makes every recovery point in the vault unreadable."
  value       = local.key_arn
}

output "vault_locked" {
  description = "Whether a retention lock is applied, and in which mode. Compliance mode cannot be undone once its grace period elapses."
  value       = var.vault_lock == null ? "unlocked" : (var.vault_lock.changeable_for_days != null ? "compliance" : "governance")
}

output "plan_id" {
  description = "Backup plan id."
  value       = aws_backup_plan.this.id
}

output "plan_arn" {
  description = "Backup plan ARN."
  value       = aws_backup_plan.this.arn
}

output "plan_version" {
  description = "Plan version. It changes whenever a rule changes, which is what a recovery point records having been taken under."
  value       = aws_backup_plan.this.version
}

output "selection_id" {
  description = "Selection binding the cluster to the plan."
  value       = aws_backup_selection.this.id
}

output "backup_role_arn" {
  description = "Role AWS Backup assumes to run the jobs."
  value       = local.role_arn
}

output "rule_summary" {
  description = "What each rule does, in the terms an operator needs during a recovery: when it runs, how long it keeps, and whether it feeds point-in-time restore."
  value = {
    for key, rule in var.backup_rules : key => {
      schedule           = rule.schedule
      retention_days     = rule.delete_after_days
      point_in_time      = rule.enable_continuous_backup
      copied_to          = var.copy_destination_vault_arn
      copy_retention_day = rule.copy_delete_after_days != null ? rule.copy_delete_after_days : rule.delete_after_days
    }
  }
}

output "point_in_time_window_days" {
  description = "How far back a point-in-time restore can reach through this plan, or null when no rule enables continuous backup."
  value       = one([for rule in var.backup_rules : rule.delete_after_days if rule.enable_continuous_backup])
}

output "job_alarm_names" {
  description = "Job alarm names, keyed by the concern each one covers."
  value       = { for key, alarm in aws_cloudwatch_metric_alarm.jobs : key => alarm.alarm_name }
}

output "notifications_configured" {
  description = "Whether AWS Backup publishes job events anywhere. False means a failed job is visible only in the console and in the job alarms."
  value       = var.notification_topic_arn != null
}

output "unalarmed_reason" {
  description = "Why the job alarms were not created, or null when they were."
  value = (
    !var.create_job_alarms ? "create_job_alarms is false." :
    length(var.alarm_actions) == 0 ? "No alarm_actions were supplied, and an alarm that notifies nobody is decoration." :
    null
  )
}
