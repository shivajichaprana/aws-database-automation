output "state_machine_arn" {
  description = "Drill state machine. Start an execution against it to run a drill outside the schedule."
  value       = aws_sfn_state_machine.this.arn
}

output "state_machine_name" {
  description = "Drill state machine name."
  value       = aws_sfn_state_machine.this.name
}

output "function_name" {
  description = "Function performing the individual drill steps."
  value       = aws_lambda_function.this.function_name
}

output "function_arn" {
  description = "ARN of the drill function."
  value       = aws_lambda_function.this.arn
}

output "armed" {
  description = <<-EOT
    Whether this deployment will actually promote a reader. False means every
    step runs and the promotion is withheld, which is the shipped default.
  EOT
  value       = var.allow_failover
}

output "poll_budget_seconds" {
  description = <<-EOT
    How long the drill waits before calling a failover broken rather than slow:
    poll_interval_seconds multiplied by max_poll_attempts. A recovery slower than
    this is reported as timed out, which is why the slow-drill threshold has to
    sit below it.
  EOT
  value       = local.poll_budget_seconds
}

output "alert_topic_arn" {
  description = "Topic carrying drill reports and alarm notifications."
  value       = local.topic_arn
}

output "notification_key_arn" {
  description = "Key encrypting the drill topic, or null when the topic is unencrypted or supplied from elsewhere."
  value       = local.topic_key_arn
}

output "metric_namespace" {
  description = "Namespace the drill metrics are published to."
  value       = var.metric_namespace
}

output "metric_names" {
  description = "Metrics the drill publishes, for building a dashboard or a query against them."
  value       = ["DrillsRun", "DrillSucceeded", "DrillFailed", "DrillDeclined", "FailoverSeconds"]
}

output "alarm_names" {
  description = "Alarm names, keyed by the concern each one covers."
  value       = { for k, v in aws_cloudwatch_metric_alarm.this : k => v.alarm_name }
}

output "schedule_rule_name" {
  description = "EventBridge rule starting the drill, or null when it runs on demand only."
  value       = one(aws_cloudwatch_event_rule.schedule[*].name)
}

output "lambda_role_arn" {
  description = "Role the drill function assumes. It carries the failover permission only when the drill is armed."
  value       = local.lambda_role_arn
}

output "state_machine_role_arn" {
  description = "Role the state machine assumes."
  value       = local.state_machine_role_arn
}

output "schedule_role_arn" {
  description = "Role EventBridge assumes to start the drill, or null when there is no schedule."
  value       = one(aws_iam_role.schedule[*].arn)
}

output "function_log_group_name" {
  description = "Log group holding the drill function's own output."
  value       = aws_cloudwatch_log_group.function.name
}

output "execution_log_group_name" {
  description = "Log group holding the execution history, including the state each step recorded."
  value       = aws_cloudwatch_log_group.state_machine.name
}
