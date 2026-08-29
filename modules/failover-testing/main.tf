data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  function_name      = "${var.name}-failover-tester"
  state_machine_name = "${var.name}-failover-drill"

  create_topic = var.sns_topic_arn == null
  create_key   = local.create_topic && var.sns_kms_key_arn == null && var.create_kms_key

  topic_arn     = var.sns_topic_arn != null ? var.sns_topic_arn : aws_sns_topic.this[0].arn
  topic_key_arn = var.sns_kms_key_arn != null ? var.sns_kms_key_arn : (local.create_key ? aws_kms_key.this[0].arn : null)

  create_lambda_role = var.lambda_role_arn == null
  lambda_role_arn    = var.lambda_role_arn != null ? var.lambda_role_arn : aws_iam_role.lambda[0].arn

  create_state_machine_role = var.state_machine_role_arn == null
  state_machine_role_arn    = var.state_machine_role_arn != null ? var.state_machine_role_arn : aws_iam_role.state_machine[0].arn

  # How long the drill is willing to wait before calling a failover broken rather
  # than slow. Two settings that look independent are related through this
  # number, and both relationships are checked before anything is created.
  poll_budget_seconds = var.poll_interval_seconds * var.max_poll_attempts

  # A rate() schedule can be compared against the execution timeout; a cron()
  # schedule cannot be parsed here, so the overlap check applies to the rate form
  # only and is skipped rather than guessed for the other.
  schedule_is_rate  = can(regex("^rate\\(([0-9]+) (minute|minutes|hour|hours|day|days)\\)$", var.schedule_expression))
  schedule_rate     = local.schedule_is_rate ? regex("^rate\\(([0-9]+) (minute|minutes|hour|hours|day|days)\\)$", var.schedule_expression) : ["0", "days"]
  rate_unit_seconds = { minute = 60, minutes = 60, hour = 3600, hours = 3600, day = 86400, days = 86400 }

  schedule_interval_seconds = local.schedule_is_rate ? tonumber(local.schedule_rate[0]) * local.rate_unit_seconds[local.schedule_rate[1]] : null

  alarm_actions = distinct(compact(concat([local.topic_arn], var.additional_alarm_actions)))

  tags = merge(var.tags, { Component = "failover-drill" })
}

# ---------------------------------------------------------------------------
# Reporting destination
#
# The topic carries two kinds of traffic that arrive by different routes: the
# drill's own report, published by the function through its IAM role, and the
# alarm notifications, published by CloudWatch as a service principal. The second
# route is why the key exists — see create_kms_key.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "kms" {
  count = local.create_key ? 1 : 0

  statement {
    sid       = "AllowAccountAdministration"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "AllowCloudWatchAlarmsToPublish"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:GenerateDataKeyWithoutPlaintext"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_kms_key" "this" {
  count = local.create_key ? 1 : 0

  description             = "Encrypts failover drill notifications for ${var.cluster_identifier}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.kms[0].json

  tags = local.tags
}

resource "aws_kms_alias" "this" {
  count = local.create_key ? 1 : 0

  name          = "alias/${var.name}-failover-drill"
  target_key_id = aws_kms_key.this[0].key_id
}

resource "aws_sns_topic" "this" {
  count = local.create_topic ? 1 : 0

  name              = "${var.name}-failover-drill"
  kms_master_key_id = local.topic_key_arn

  tags = local.tags
}

resource "aws_sns_topic_subscription" "email" {
  for_each = local.create_topic ? toset(var.alert_email_addresses) : toset([])

  topic_arn = aws_sns_topic.this[0].arn
  protocol  = "email"
  endpoint  = each.value
}

# ---------------------------------------------------------------------------
# The drill function
# ---------------------------------------------------------------------------

data "archive_file" "function" {
  type        = "zip"
  source_dir  = "${path.module}/../../lambda/failover-tester"
  output_path = "${path.module}/.terraform-build/failover-tester.zip"
  excludes    = ["README.md", "requirements.txt", "__pycache__"]
}

resource "aws_cloudwatch_log_group" "function" {
  name              = "/aws/lambda/${local.function_name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.log_kms_key_arn

  tags = local.tags
}

data "aws_iam_policy_document" "lambda_assume" {
  count = local.create_lambda_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "lambda" {
  count = local.create_lambda_role ? 1 : 0

  # RDS describe actions do not support resource-level permissions, so reading
  # the cluster is necessarily account-wide. That is acceptable precisely because
  # it is a read; the one call that changes something is scoped below.
  statement {
    sid    = "AllowClusterInspection"
    effect = "Allow"
    actions = [
      "rds:DescribeDBClusters",
      "rds:DescribeDBInstances",
    ]
    resources = ["*"]
  }

  # The permission follows the flag. An unarmed drill's role does not carry this
  # statement at all, so whether a deployment can fail over a production database
  # is answerable from IAM rather than from an environment variable.
  dynamic "statement" {
    for_each = var.allow_failover ? toset(["armed"]) : toset([])

    content {
      sid       = "AllowFailoverOfThisClusterOnly"
      effect    = "Allow"
      actions   = ["rds:FailoverDBCluster"]
      resources = [var.cluster_arn]
    }
  }

  statement {
    sid       = "AllowDrillMetrics"
    effect    = "Allow"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [var.metric_namespace]
    }
  }

  statement {
    sid       = "AllowReportPublication"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [local.topic_arn]
  }

  dynamic "statement" {
    for_each = local.topic_key_arn != null ? toset(["encrypted"]) : toset([])

    content {
      sid       = "AllowUseOfTheNotificationKey"
      effect    = "Allow"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [local.topic_key_arn]
    }
  }

  statement {
    sid    = "AllowOwnLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = [
      aws_cloudwatch_log_group.function.arn,
      "${aws_cloudwatch_log_group.function.arn}:*",
    ]
  }

  dynamic "statement" {
    for_each = var.enable_xray_tracing ? toset(["tracing"]) : toset([])

    content {
      sid    = "AllowTracing"
      effect = "Allow"
      actions = [
        "xray:PutTraceSegments",
        "xray:PutTelemetryRecords",
      ]
      resources = ["*"]
    }
  }
}

resource "aws_iam_role" "lambda" {
  count = local.create_lambda_role ? 1 : 0

  name               = "${local.function_name}-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume[0].json

  tags = local.tags
}

resource "aws_iam_role_policy" "lambda" {
  count = local.create_lambda_role ? 1 : 0

  name   = "failover-drill"
  role   = aws_iam_role.lambda[0].id
  policy = data.aws_iam_policy_document.lambda[0].json
}

resource "aws_lambda_function" "this" {
  function_name = local.function_name
  description   = "Runs one step of the ${var.cluster_identifier} failover drill"
  role          = local.lambda_role_arn
  handler       = "handler.handler"
  runtime       = "python3.12"
  architectures = ["arm64"]
  timeout       = var.lambda_timeout_seconds
  memory_size   = var.lambda_memory_size

  filename         = data.archive_file.function.output_path
  source_code_hash = data.archive_file.function.output_base64sha256

  environment {
    variables = {
      CLUSTER_IDENTIFIER = var.cluster_identifier
      ALLOW_FAILOVER     = var.allow_failover ? "true" : "false"
      TARGET_INSTANCE    = var.target_instance_identifier != null ? var.target_instance_identifier : ""
      MINIMUM_MEMBERS    = tostring(var.minimum_members)
      MAX_POLL_ATTEMPTS  = tostring(var.max_poll_attempts)
      METRIC_NAMESPACE   = var.metric_namespace
      SNS_TOPIC_ARN      = local.topic_arn
    }
  }

  dynamic "tracing_config" {
    for_each = var.enable_xray_tracing ? toset(["active"]) : toset([])

    content {
      mode = "Active"
    }
  }

  depends_on = [aws_cloudwatch_log_group.function]

  tags = local.tags

  lifecycle {
    # Two settings that look independent are the same setting seen twice. The
    # drill waits poll_interval_seconds × max_poll_attempts before giving up, and
    # the execution has to outlast that plus the invocations themselves, or the
    # machine times out first and a slow failover is reported as an orchestration
    # failure rather than as the slow failover it was.
    precondition {
      condition     = var.state_machine_timeout_seconds > local.poll_budget_seconds + (var.lambda_timeout_seconds * 4)
      error_message = "state_machine_timeout_seconds must exceed poll_interval_seconds * max_poll_attempts plus four function timeouts, so the poll budget can run out before the execution does."
    }

    # A threshold above the poll budget can never be crossed: a failover slower
    # than the budget is reported as timed out, not as slow, so the alarm would
    # be permanently silent and look like a passing signal.
    precondition {
      condition     = var.failover_seconds_threshold < local.poll_budget_seconds
      error_message = "failover_seconds_threshold must be smaller than poll_interval_seconds * max_poll_attempts, or a failover slow enough to breach it is reported as timed out instead and the alarm can never fire."
    }

    # Subscriptions belong to whoever owns the topic. Adding them to a topic
    # supplied from elsewhere would have this module quietly managing somebody
    # else's notification list.
    precondition {
      condition     = length(var.alert_email_addresses) == 0 || var.sns_topic_arn == null
      error_message = "alert_email_addresses can only be used with the topic this module creates. Subscribe them to your own topic instead of passing sns_topic_arn."
    }
  }
}
