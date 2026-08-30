# ---------------------------------------------------------------------------
# Alarm catalogue
#
# Every alarm this module can create is declared here, and the dimensions are
# DERIVED from the scope rather than accepted as an input. That is the point of
# the table: an Aurora metric is published against DBInstanceIdentifier or
# against DBClusterIdentifier, never both, and an alarm carrying the wrong one
# sits in INSUFFICIENT_DATA for ever. On a dashboard that looks identical to an
# alarm that is simply never breaching, so the mistake is invisible in exactly
# the situation the alarm exists for. Naming a metric here also names its scope,
# and the two cannot drift apart.
#
# A threshold of null means no correct value can be stated without knowing the
# instance size or the workload. Those alarms are NOT created until a threshold
# is supplied, on the reasoning that a wrong threshold is worse than an absent
# one — too low and it pages until it is ignored, too high and it never fires
# while looking like coverage. Every uncreated alarm is reported in the
# alarms_not_created output, so the gap stays visible.
#
# Nothing here sets a unit. A unit that does not match the one the metric is
# published in produces an alarm that never evaluates, which is the same silent
# failure by a different route; omitting it lets CloudWatch match whatever is
# published.
# ---------------------------------------------------------------------------

locals {
  alarm_catalogue = {
    # ---- Instance scope: dimension DBInstanceIdentifier ----
    "cpu-high" = {
      scope       = "instance"
      metric_name = "CPUUtilization"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = 85
      requires    = null
      description = "Sustained CPU saturation on a cluster member. Queries queue behind the CPU long before it reaches 100 percent."
    }
    "memory-low" = {
      scope       = "instance"
      metric_name = "FreeableMemory"
      statistic   = "Minimum"
      operator    = "LessThanThreshold"
      threshold   = 536870912
      requires    = null
      description = "A member is running out of memory. The default is an absolute floor rather than a fraction: half a gigabyte free is trouble on any instance class."
    }
    "local-storage-low" = {
      scope       = "instance"
      metric_name = "FreeLocalStorage"
      statistic   = "Minimum"
      operator    = "LessThanThreshold"
      threshold   = 5368709120
      requires    = null
      description = "Local storage is filling. This is the scratch space sorts and temporary tables spill into, not the cluster volume, and exhausting it fails queries rather than the database."
    }
    "connections-high" = {
      scope       = "instance"
      metric_name = "DatabaseConnections"
      statistic   = "Maximum"
      operator    = "GreaterThanThreshold"
      threshold   = null
      requires    = null
      description = "Connection count approaching the limit. The limit is derived from the instance class, so the threshold has to come from whoever chose the class."
    }
    "read-latency-high" = {
      scope       = "instance"
      metric_name = "ReadLatency"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = null
      requires    = null
      description = "Reads are slower than the application tolerates. Tolerable is a property of the workload, so the threshold is supplied rather than assumed."
    }
    "write-latency-high" = {
      scope       = "instance"
      metric_name = "WriteLatency"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = null
      requires    = null
      description = "Writes are slower than the application tolerates."
    }
    "db-load-high" = {
      scope       = "instance"
      metric_name = "DBLoad"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = null
      requires    = "performance_insights"
      description = "Average active sessions above the member's capacity to run them. The only meaningful threshold is the member's vCPU count, which cannot be derived from an instance class here."
    }
    "serverless-capacity-high" = {
      scope       = "instance"
      metric_name = "ACUUtilization"
      statistic   = "Maximum"
      operator    = "GreaterThanThreshold"
      threshold   = 90
      requires    = "serverless"
      description = "A serverless member is near the top of its scaling range, so it is about to stop absorbing load by growing."
    }

    # ---- Cluster scope: dimension DBClusterIdentifier ----
    "replica-lag-high" = {
      scope       = "cluster"
      metric_name = "AuroraReplicaLagMaximum"
      statistic   = "Maximum"
      operator    = "GreaterThanThreshold"
      threshold   = 1000
      requires    = null
      description = "The furthest-behind reader is lagging the writer. Reads through the reader endpoint are returning correspondingly stale data."
    }
    "deadlocks-high" = {
      scope       = "cluster"
      metric_name = "Deadlocks"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = 1
      requires    = null
      description = "Transactions are deadlocking repeatedly. Occasional deadlocks are normal; a sustained rate is a lock-ordering problem in the application."
    }
    "volume-bytes-used-high" = {
      scope       = "cluster"
      metric_name = "VolumeBytesUsed"
      statistic   = "Maximum"
      operator    = "GreaterThanThreshold"
      threshold   = null
      requires    = null
      description = "Cluster volume growth. Aurora storage grows on demand, so this is a cost and capacity-planning signal and its threshold belongs to the owner of the budget."
    }
  }

  catalogue_keys = keys(local.alarm_catalogue)

  requirement_met = {
    performance_insights = var.performance_insights_enabled
    serverless           = var.has_serverless_members
  }

  effective_thresholds = {
    for key, alarm in local.alarm_catalogue :
    key => lookup(var.alarm_thresholds, key, alarm.threshold)
  }

  # One state per catalogue entry, so "why is this alarm not there" is answered
  # by an output rather than by reading the module.
  alarm_state = {
    for key, alarm in local.alarm_catalogue : key => (
      contains(var.disabled_alarms, key) ? "disabled" :
      alarm.requires != null && !lookup(local.requirement_met, alarm.requires, false) ? "requirement-not-met" :
      local.effective_thresholds[key] == null ? "no-threshold-supplied" :
      "created"
    )
  }

  enabled_alarms = {
    for key, alarm in local.alarm_catalogue : key => alarm
    if var.create_alarms && local.alarm_state[key] == "created"
  }

  cluster_alarms = { for key, alarm in local.enabled_alarms : key => alarm if alarm.scope == "cluster" }

  # concat with a leading empty map so the expansion always has an argument:
  # merge() with none is an error, and an empty alarm set is a legitimate state.
  instance_alarm_pairs = merge(concat([{}], [
    for key, alarm in local.enabled_alarms : {
      for instance_key, instance_id in var.instance_identifiers :
      "${key}/${instance_key}" => {
        alarm_key    = key
        instance_key = instance_key
        instance_id  = instance_id
        metric_name  = alarm.metric_name
        statistic    = alarm.statistic
        operator     = alarm.operator
        threshold    = local.effective_thresholds[key]
        description  = alarm.description
      }
    } if alarm.scope == "instance"
  ])...)
}

# Catalogue membership is checked against the table rather than in a validation
# block, because a validation block can only see its own variable and the table
# is a local.
resource "terraform_data" "alarm_inputs" {
  input = {
    thresholds = keys(var.alarm_thresholds)
    disabled   = tolist(var.disabled_alarms)
  }

  lifecycle {
    precondition {
      condition     = length(setsubtract(keys(var.alarm_thresholds), local.catalogue_keys)) == 0
      error_message = "alarm_thresholds names alarms that do not exist: ${join(", ", setsubtract(keys(var.alarm_thresholds), local.catalogue_keys))}. Known alarms: ${join(", ", local.catalogue_keys)}."
    }

    precondition {
      condition     = length(setsubtract(var.disabled_alarms, local.catalogue_keys)) == 0
      error_message = "disabled_alarms names alarms that do not exist: ${join(", ", setsubtract(var.disabled_alarms, local.catalogue_keys))}. Known alarms: ${join(", ", local.catalogue_keys)}."
    }
  }
}

# ---------------------------------------------------------------------------
# Alarms
#
# Missing data is treated as not breaching throughout, matching the drill
# alarms. A member that has been removed stops publishing, and a removed member
# is a change to this configuration rather than a page.
#
# No OK actions and no insufficient-data actions: a recovery notice from a gauge
# alarm says the metric came back under the line, which the graph already says,
# and on a cluster whose membership changes the insufficient-data transition is
# routine.
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "cluster" {
  for_each = local.cluster_alarms

  alarm_name        = "${var.name}-${each.key}"
  alarm_description = each.value.description

  namespace   = "AWS/RDS"
  metric_name = each.value.metric_name
  statistic   = each.value.statistic
  dimensions  = { DBClusterIdentifier = var.cluster_identifier }

  comparison_operator = each.value.operator
  threshold           = local.effective_thresholds[each.key]
  period              = var.alarm_period_seconds
  evaluation_periods  = var.alarm_evaluation_periods
  treat_missing_data  = "notBreaching"

  alarm_actions             = local.alarm_actions
  ok_actions                = []
  insufficient_data_actions = []

  tags = merge(local.tags, { Scope = "cluster" })
}

resource "aws_cloudwatch_metric_alarm" "instance" {
  for_each = local.instance_alarm_pairs

  alarm_name        = "${var.name}-${each.value.alarm_key}-${each.value.instance_key}"
  alarm_description = each.value.description

  namespace   = "AWS/RDS"
  metric_name = each.value.metric_name
  statistic   = each.value.statistic
  dimensions  = { DBInstanceIdentifier = each.value.instance_id }

  comparison_operator = each.value.operator
  threshold           = each.value.threshold
  period              = var.alarm_period_seconds
  evaluation_periods  = var.alarm_evaluation_periods
  treat_missing_data  = "notBreaching"

  alarm_actions             = local.alarm_actions
  ok_actions                = []
  insufficient_data_actions = []

  tags = merge(local.tags, { Scope = "instance" })
}

locals {
  alarm_omission_reasons = {
    "disabled"              = "Named in disabled_alarms."
    "requirement-not-met"   = "The configuration this alarm reads does not exist on this cluster."
    "no-threshold-supplied" = "No threshold: the correct value depends on the instance size or the workload. Set one in alarm_thresholds."
  }

  alarms_not_created = var.create_alarms ? {
    for key, state in local.alarm_state :
    key => local.alarm_omission_reasons[state] if state != "created"
    } : {
    for key in local.catalogue_keys : key => "create_alarms is false."
  }
}
