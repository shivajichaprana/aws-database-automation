data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  create_topic = var.sns_topic_arn == null
  create_key   = local.create_topic && var.sns_kms_key_arn == null && var.create_kms_key

  topic_arn     = var.sns_topic_arn != null ? var.sns_topic_arn : aws_sns_topic.this[0].arn
  topic_key_arn = var.sns_kms_key_arn != null ? var.sns_kms_key_arn : (local.create_key ? aws_kms_key.this[0].arn : null)

  alarm_actions = distinct(compact(concat([local.topic_arn], var.additional_alarm_actions)))

  dashboard_name = var.dashboard_name != null ? var.dashboard_name : "${var.name}-database"

  tags = merge(var.tags, { Component = "database-monitoring" })
}

# ---------------------------------------------------------------------------
# Notification destination
#
# One topic carries everything an operator would want to hear about this
# database: the alarms below, and — when the backup vault is pointed at it — the
# job notifications from AWS Backup. Both arrive as a service principal rather
# than through an IAM role, which is what makes the key and the topic policy
# below load-bearing rather than decorative.
#
# The failure this guards against is quiet. A topic whose key policy omits the
# publishing service accepts the notification configuration, reports healthy, and
# delivers nothing; there is no error anywhere to notice.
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
    sid       = "AllowPublishingServicesToUseTheKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:GenerateDataKeyWithoutPlaintext"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = var.notification_publisher_services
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

  description             = "Encrypts database alarm and backup notifications for ${var.cluster_identifier}"
  enable_key_rotation     = true
  deletion_window_in_days = var.kms_deletion_window_days
  policy                  = data.aws_iam_policy_document.kms[0].json

  tags = merge(local.tags, { Name = "${var.name}-database-alerts" })
}

resource "aws_kms_alias" "this" {
  count = local.create_key ? 1 : 0

  name          = "alias/${var.name}-database-alerts"
  target_key_id = aws_kms_key.this[0].key_id
}

resource "aws_sns_topic" "this" {
  count = local.create_topic ? 1 : 0

  name              = "${var.name}-database-alerts"
  kms_master_key_id = local.topic_key_arn

  tags = local.tags
}

# Attaching a policy REPLACES the implicit one that allowed the owning account to
# manage and publish to its own topic, so the owner statement is written out here
# rather than assumed. Leaving it out would produce a topic nobody in the account
# could subscribe to or publish to.
data "aws_iam_policy_document" "topic" {
  count = local.create_topic ? 1 : 0

  statement {
    sid    = "AllowAccountToManageTopic"
    effect = "Allow"
    actions = [
      "SNS:AddPermission",
      "SNS:DeleteTopic",
      "SNS:GetTopicAttributes",
      "SNS:ListSubscriptionsByTopic",
      "SNS:Publish",
      "SNS:RemovePermission",
      "SNS:SetTopicAttributes",
      "SNS:Subscribe",
    ]
    resources = [aws_sns_topic.this[0].arn]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "AllowPublishingServicesToPublish"
    effect    = "Allow"
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.this[0].arn]

    principals {
      type        = "Service"
      identifiers = var.notification_publisher_services
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "this" {
  count = local.create_topic ? 1 : 0

  arn    = aws_sns_topic.this[0].arn
  policy = data.aws_iam_policy_document.topic[0].json
}

resource "aws_sns_topic_subscription" "email" {
  for_each = local.create_topic ? toset(var.alert_email_addresses) : toset([])

  topic_arn = aws_sns_topic.this[0].arn
  protocol  = "email"
  endpoint  = each.value
}
