# ---------------------------------------------------------------------------
# Alarms
#
# The set is declared as data so that the whole alarm surface reads as one
# table, and so the six alarms cannot drift apart in period, action or missing-
# data handling.
#
# Every alarm treats missing data as not breaching. On a weekly drill most
# evaluation periods contain no datapoint at all, and "no drill in this window"
# is the normal state rather than a failure — which is also why there is no
# "the drill has stopped running" alarm here. Detecting that requires an
# observer outside the drill: a CloudWatch alarm cannot distinguish a schedule
# that stopped firing from one that has not fired yet, and its evaluation period
# is capped at a day. The rule is managed by this configuration, so a rule
# disabled by hand surfaces as drift on the next plan. That is the detection
# route, and it is deliberate rather than an omission.
#
# General cluster health — replica lag, connections, storage, CPU — is not here.
# These alarms are about the drill: whether it ran, whether it passed, and
# whether the failover it measured was fast enough to survive.
# ---------------------------------------------------------------------------

locals {
  drill_dimensions = { ClusterIdentifier = var.cluster_identifier }

  state_machine_alarms = {
    "orchestration-failed" = {
      namespace           = "AWS/States"
      metric_name         = "ExecutionsFailed"
      statistic           = "Sum"
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      dimensions          = { StateMachineArn = aws_sfn_state_machine.this.arn }
      description         = "A failover drill execution ended in failure. Either a step failed, or the drill ran and did not pass."
    }
    "orchestration-timed-out" = {
      namespace           = "AWS/States"
      metric_name         = "ExecutionsTimedOut"
      statistic           = "Sum"
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      dimensions          = { StateMachineArn = aws_sfn_state_machine.this.arn }
      description         = "A failover drill execution hit its timeout, so it stopped without reporting an outcome either way."
    }
  }

  schedule_alarms = var.enable_schedule ? {
    "schedule-delivery-failed" = {
      namespace           = "AWS/Events"
      metric_name         = "FailedInvocations"
      statistic           = "Sum"
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      dimensions          = { RuleName = aws_cloudwatch_event_rule.schedule[0].name }
      description         = "The schedule fired but the drill could not be started, so no drill ran and nothing else would have said so."
    }
  } : {}

  drill_alarms = {
    "drill-failed" = {
      namespace           = var.metric_namespace
      metric_name         = "DrillFailed"
      statistic           = "Sum"
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      dimensions          = local.drill_dimensions
      description         = "A failover drill did not pass: the promotion did not complete, or the cluster did not come back whole."
    }
    "drill-declined" = {
      namespace           = var.metric_namespace
      metric_name         = "DrillDeclined"
      statistic           = "Sum"
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      dimensions          = local.drill_dimensions
      description         = "The drill declined to run because the cluster was not safe to drill. A drill that keeps declining is exercising nothing."
    }
    "failover-slow" = {
      namespace           = var.metric_namespace
      metric_name         = "FailoverSeconds"
      statistic           = "Maximum"
      comparison_operator = "GreaterThanThreshold"
      threshold           = var.failover_seconds_threshold
      dimensions          = local.drill_dimensions
      description         = "The cluster failed over, but more slowly than the application is expected to tolerate."
    }
  }

  alarm_definitions = merge(local.drill_alarms, local.state_machine_alarms, local.schedule_alarms)
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each = var.create_alarms ? local.alarm_definitions : {}

  alarm_name        = "${var.name}-${each.key}"
  alarm_description = each.value.description

  namespace   = each.value.namespace
  metric_name = each.value.metric_name
  statistic   = each.value.statistic
  dimensions  = each.value.dimensions

  comparison_operator = each.value.comparison_operator
  threshold           = each.value.threshold
  period              = var.alarm_period_seconds
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"

  alarm_actions = local.alarm_actions

  # No OK actions. Every alarm here fires on something happening and returns to
  # OK when that datapoint ages out of the window rather than because anything
  # was fixed, so an OK notification would carry no information beyond "a week
  # has gone by". The same reasoning applies to insufficient data, which on a
  # weekly drill is the normal state.
  ok_actions                = []
  insufficient_data_actions = []

  tags = local.tags
}
