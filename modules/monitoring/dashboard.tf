# ---------------------------------------------------------------------------
# Dashboard
#
# The widgets are grouped by the question they answer during an incident rather
# than by metric namespace: is the cluster keeping up, is any member starved, is
# replication healthy, and did last night's backup run. Widget coordinates are
# deliberately omitted so CloudWatch flows them in declaration order — one less
# thing to get arithmetically wrong when a widget is added or dropped.
#
# Widgets whose metrics only exist under a particular configuration are dropped
# rather than shipped empty, because a graph with no line is indistinguishable
# from a healthy one.
#
# Each widget is carried as an ENCODED string until the body is assembled. A
# metric widget and an alarm widget have genuinely different property sets, and
# concatenating lists of objects that do not share a shape asks Terraform to
# unify two object types that have no common form. Encoding first makes every
# group a list of strings, which concatenates without argument, and decoding at
# the end restores the structure so the body is still built by jsonencode rather
# than by string assembly.
# ---------------------------------------------------------------------------

locals {
  dashboard_region = data.aws_region.current.name
  instance_ids     = values(var.instance_identifiers)
  has_instances    = length(local.instance_ids) > 0

  cluster_widget_json = [
    jsonencode({
      type   = "metric"
      width  = 12
      height = 6
      properties = {
        title   = "Replication lag (worst reader)"
        region  = local.dashboard_region
        period  = var.dashboard_period_seconds
        stat    = "Maximum"
        view    = "timeSeries"
        stacked = false
        metrics = [["AWS/RDS", "AuroraReplicaLagMaximum", "DBClusterIdentifier", var.cluster_identifier]]
      }
    }),
    jsonencode({
      type   = "metric"
      width  = 12
      height = 6
      properties = {
        title   = "Cluster volume and deadlocks"
        region  = local.dashboard_region
        period  = var.dashboard_period_seconds
        stat    = "Maximum"
        view    = "timeSeries"
        stacked = false
        metrics = [
          ["AWS/RDS", "VolumeBytesUsed", "DBClusterIdentifier", var.cluster_identifier],
          ["AWS/RDS", "Deadlocks", "DBClusterIdentifier", var.cluster_identifier],
        ]
      }
    }),
  ]

  instance_widget_specs = [
    { title = "CPU by member", metric = "CPUUtilization", stat = "Average" },
    { title = "Freeable memory by member", metric = "FreeableMemory", stat = "Minimum" },
    { title = "Connections by member", metric = "DatabaseConnections", stat = "Maximum" },
    { title = "Free local storage by member", metric = "FreeLocalStorage", stat = "Minimum" },
  ]

  instance_widget_json = local.has_instances ? [
    for spec in local.instance_widget_specs : jsonencode({
      type   = "metric"
      width  = 12
      height = 6
      properties = {
        title   = spec.title
        region  = local.dashboard_region
        period  = var.dashboard_period_seconds
        stat    = spec.stat
        view    = "timeSeries"
        stacked = false
        metrics = [for id in local.instance_ids : ["AWS/RDS", spec.metric, "DBInstanceIdentifier", id]]
      }
    })
  ] : []

  # Performance Insights reports database load as average active sessions, split
  # into the part waiting on CPU and the part waiting on everything else. The
  # split is what turns "the database is slow" into a direction to look in.
  performance_insights_widget_json = var.performance_insights_enabled && local.has_instances ? [
    jsonencode({
      type   = "metric"
      width  = 24
      height = 6
      properties = {
        title   = "Database load: active sessions, CPU against everything else"
        region  = local.dashboard_region
        period  = var.dashboard_period_seconds
        stat    = "Average"
        view    = "timeSeries"
        stacked = false
        metrics = flatten([
          for id in local.instance_ids : [
            ["AWS/RDS", "DBLoad", "DBInstanceIdentifier", id],
            ["AWS/RDS", "DBLoadCPU", "DBInstanceIdentifier", id],
            ["AWS/RDS", "DBLoadNonCPU", "DBInstanceIdentifier", id],
          ]
        ])
      }
    }),
  ] : []

  serverless_widget_json = var.has_serverless_members && local.has_instances ? [
    jsonencode({
      type   = "metric"
      width  = 12
      height = 6
      properties = {
        title   = "Serverless capacity in use"
        region  = local.dashboard_region
        period  = var.dashboard_period_seconds
        stat    = "Maximum"
        view    = "timeSeries"
        stacked = false
        metrics = flatten([
          for id in local.instance_ids : [
            ["AWS/RDS", "ServerlessDatabaseCapacity", "DBInstanceIdentifier", id],
            ["AWS/RDS", "ACUUtilization", "DBInstanceIdentifier", id],
          ]
        ])
      }
    }),
  ] : []

  # A daily period, because backup job counts are a daily event rather than a
  # time series: at a five-minute resolution the graph is empty except for one
  # spike nobody is looking at.
  backup_widget_json = var.backup_vault_name != null ? [
    jsonencode({
      type   = "metric"
      width  = 12
      height = 6
      properties = {
        title   = "Backup jobs"
        region  = local.dashboard_region
        period  = 86400
        stat    = "Sum"
        view    = "timeSeries"
        stacked = false
        metrics = [
          ["AWS/Backup", "NumberOfBackupJobsCompleted", "BackupVaultName", var.backup_vault_name],
          ["AWS/Backup", "NumberOfBackupJobsFailed", "BackupVaultName", var.backup_vault_name],
          ["AWS/Backup", "NumberOfBackupJobsExpired", "BackupVaultName", var.backup_vault_name],
        ]
      }
    }),
  ] : []

  alarm_arns = concat(
    [for alarm in aws_cloudwatch_metric_alarm.cluster : alarm.arn],
    [for alarm in aws_cloudwatch_metric_alarm.instance : alarm.arn],
  )

  alarm_widget_json = length(local.alarm_arns) > 0 ? [
    jsonencode({
      type   = "alarm"
      width  = 24
      height = 6
      properties = {
        title  = "Database alarms"
        alarms = local.alarm_arns
      }
    }),
  ] : []

  dashboard_widget_json = concat(
    local.cluster_widget_json,
    local.instance_widget_json,
    local.performance_insights_widget_json,
    local.serverless_widget_json,
    local.backup_widget_json,
    local.alarm_widget_json,
  )
}

resource "aws_cloudwatch_dashboard" "this" {
  count = var.create_dashboard ? 1 : 0

  dashboard_name = local.dashboard_name
  dashboard_body = jsonencode({ widgets = [for widget in local.dashboard_widget_json : jsondecode(widget)] })
}
