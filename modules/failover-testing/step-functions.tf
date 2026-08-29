# ---------------------------------------------------------------------------
# Orchestration
#
# The drill is a state machine rather than one long function call because the
# interesting failures are per-step: a promotion that was requested but never
# finished, a verification that found the cluster short a member, a report that
# could not be published. Each of those is a distinct state with its own retry
# policy and its own line in the execution history.
#
# One state is deliberately not retried. TriggerFailover performs the only
# non-idempotent call in the drill, and a retried transport error there would
# promote a second time — which on a two-member cluster means failing straight
# back, doubling the disruption for a step that may well have succeeded.
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "state_machine" {
  name              = "/aws/vendedlogs/states/${local.state_machine_name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.log_kms_key_arn

  tags = local.tags
}

data "aws_iam_policy_document" "state_machine_assume" {
  count = local.create_state_machine_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "state_machine" {
  count = local.create_state_machine_role ? 1 : 0

  statement {
    sid       = "AllowInvokingTheDrillFunction"
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.this.arn]
  }

  # Vended log delivery is configured on the delivery itself rather than on a log
  # group, so these actions have no resource to be scoped to. They are the
  # documented set for execution logging and nothing more.
  statement {
    sid    = "AllowExecutionLogDelivery"
    effect = "Allow"
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = var.enable_xray_tracing ? toset(["tracing"]) : toset([])

    content {
      sid    = "AllowTracing"
      effect = "Allow"
      actions = [
        "xray:PutTraceSegments",
        "xray:PutTelemetryRecords",
        "xray:GetSamplingRules",
        "xray:GetSamplingTargets",
      ]
      resources = ["*"]
    }
  }
}

resource "aws_iam_role" "state_machine" {
  count = local.create_state_machine_role ? 1 : 0

  name               = "${local.state_machine_name}-role"
  assume_role_policy = data.aws_iam_policy_document.state_machine_assume[0].json

  tags = local.tags
}

resource "aws_iam_role_policy" "state_machine" {
  count = local.create_state_machine_role ? 1 : 0

  name   = "failover-drill"
  role   = aws_iam_role.state_machine[0].id
  policy = data.aws_iam_policy_document.state_machine[0].json
}

resource "aws_sfn_state_machine" "this" {
  name     = local.state_machine_name
  type     = "STANDARD"
  role_arn = local.state_machine_role_arn

  definition = templatefile("${path.module}/state-machine.asl.json.tftpl", {
    partition                     = data.aws_partition.current.partition
    function_arn                  = aws_lambda_function.this.arn
    cluster_identifier            = var.cluster_identifier
    poll_interval_seconds         = var.poll_interval_seconds
    max_poll_attempts             = var.max_poll_attempts
    state_machine_timeout_seconds = var.state_machine_timeout_seconds
  })

  logging_configuration {
    log_destination = "${aws_cloudwatch_log_group.state_machine.arn}:*"
    level           = var.state_machine_log_level

    # Execution data is the cluster's shape and the measurements taken from it.
    # The drill never handles a credential — that is the whole point of the
    # master password living in a secret RDS owns — so there is nothing here that
    # would be unsafe to keep alongside the execution history.
    include_execution_data = true
  }

  tracing_configuration {
    enabled = var.enable_xray_tracing
  }

  tags = local.tags

  lifecycle {
    # Two drills running at once on one cluster is the incident the drill exists
    # to prevent, so a rate() schedule shorter than the execution timeout is
    # rejected. A cron() expression cannot be evaluated here, so this check is
    # skipped for that form rather than guessed at.
    precondition {
      condition     = (!var.enable_schedule || local.schedule_interval_seconds == null) ? true : local.schedule_interval_seconds > var.state_machine_timeout_seconds
      error_message = "schedule_expression fires more often than state_machine_timeout_seconds, so two drills could run against the same cluster at once. Lengthen the interval or shorten the timeout."
    }
  }
}

# ---------------------------------------------------------------------------
# Schedule
#
# EventBridge evaluates rule expressions in UTC. A drill wants a fixed, boring
# slot rather than a local-time one, so that is a feature here rather than the
# limitation it is for a maintenance window.
#
# A rule that is disabled outside this configuration will not fire and nothing
# inside the drill can notice: an alarm on a metric the drill publishes cannot
# distinguish "has not run" from "has not run yet". What does notice is the plan
# — the rule is managed here, so a hand-disabled rule shows up as drift. The
# module README records that as the intended detection route.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "schedule_assume" {
  count = var.enable_schedule ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.schedule[0].arn]
    }
  }
}

data "aws_iam_policy_document" "schedule" {
  count = var.enable_schedule ? 1 : 0

  statement {
    sid       = "AllowStartingTheDrill"
    effect    = "Allow"
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.this.arn]
  }
}

resource "aws_iam_role" "schedule" {
  count = var.enable_schedule ? 1 : 0

  name               = "${local.state_machine_name}-schedule-role"
  assume_role_policy = data.aws_iam_policy_document.schedule_assume[0].json

  tags = local.tags
}

resource "aws_iam_role_policy" "schedule" {
  count = var.enable_schedule ? 1 : 0

  name   = "start-failover-drill"
  role   = aws_iam_role.schedule[0].id
  policy = data.aws_iam_policy_document.schedule[0].json
}

resource "aws_cloudwatch_event_rule" "schedule" {
  count = var.enable_schedule ? 1 : 0

  name                = "${local.state_machine_name}-schedule"
  description         = "Runs the ${var.cluster_identifier} failover drill"
  schedule_expression = var.schedule_expression

  tags = local.tags
}

resource "aws_cloudwatch_event_target" "schedule" {
  count = var.enable_schedule ? 1 : 0

  rule     = aws_cloudwatch_event_rule.schedule[0].name
  arn      = aws_sfn_state_machine.this.arn
  role_arn = aws_iam_role.schedule[0].arn

  # The machine reads the cluster from its own definition rather than from the
  # execution input, so a drill started by hand with an empty input behaves
  # identically to a scheduled one.
  input = jsonencode({ source = "schedule" })
}
