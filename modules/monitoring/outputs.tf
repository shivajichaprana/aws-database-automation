output "alert_topic_arn" {
  description = "Topic carrying alarm notifications, and backup job notifications when a vault is pointed at it."
  value       = local.topic_arn
}

output "alert_topic_kms_key_arn" {
  description = "Key encrypting the created topic, or null when the topic was supplied or left unencrypted."
  value       = local.topic_key_arn
}

output "cluster_alarm_names" {
  description = "Cluster-scoped alarm names, keyed by catalogue entry."
  value       = { for key, alarm in aws_cloudwatch_metric_alarm.cluster : key => alarm.alarm_name }
}

output "instance_alarm_names" {
  description = "Instance-scoped alarm names, keyed by catalogue entry and member."
  value       = { for key, alarm in aws_cloudwatch_metric_alarm.instance : key => alarm.alarm_name }
}

output "alarm_arns" {
  description = "Every alarm this module created, for wiring into a wider alerting configuration."
  value       = local.alarm_arns
}

output "alarms_not_created" {
  description = <<-EOT
    Catalogue entries that produced no alarm, and why.

    Read this after the first apply. An alarm listed here is coverage the cluster
    does not have, which is worth knowing deliberately rather than discovering
    during the incident it would have caught.
  EOT
  value       = local.alarms_not_created
}

output "alarm_catalogue" {
  description = "The alarm table this module offers: scope, metric and effective threshold for every entry."
  value = {
    for key, alarm in local.alarm_catalogue : key => {
      scope       = alarm.scope
      metric_name = alarm.metric_name
      statistic   = alarm.statistic
      threshold   = local.effective_thresholds[key]
      state       = local.alarm_state[key]
    }
  }
}

output "dashboard_name" {
  description = "Dashboard name, or null when no dashboard was created."
  value       = var.create_dashboard ? local.dashboard_name : null
}

output "dashboard_url" {
  description = "Console link to the dashboard, or null when no dashboard was created."
  value       = var.create_dashboard ? "https://${local.dashboard_region}.console.aws.amazon.com/cloudwatch/home?region=${local.dashboard_region}#dashboards:name=${local.dashboard_name}" : null
}
