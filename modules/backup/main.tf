data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  vault_name = var.vault_name != null ? var.vault_name : "${var.name}-backup"
  plan_name  = "${var.name}-plan"
  role_name  = "${var.name}-backup-role"

  create_key = var.kms_key_arn == null && var.create_kms_key
  key_arn    = var.kms_key_arn != null ? var.kms_key_arn : (local.create_key ? aws_kms_key.this[0].arn : null)

  create_role = var.backup_role_arn == null

  # The role is admitted to the key by ARN rather than by reference, so the key
  # does not have to wait for the role it grants. The prediction is built from
  # the same name the role resource uses, so the two cannot disagree.
  predicted_role_arn = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${local.role_name}"
  role_arn           = var.backup_role_arn != null ? var.backup_role_arn : local.predicted_role_arn

  copy_enabled = var.copy_destination_vault_arn != null

  # A rule asking for a copy retention with nowhere to copy to is a mistake worth
  # reporting rather than silently ignoring.
  rules_wanting_copy = [for key, rule in var.backup_rules : key if rule.copy_delete_after_days != null]

  retention_days = [for rule in var.backup_rules : rule.delete_after_days]

  # The key the vault writes with, plus the keys the source data is read under.
  granted_key_arns = distinct(compact(concat([local.key_arn], var.source_kms_key_arns)))

  key_actions = [
    "kms:CreateGrant",
    "kms:Decrypt",
    "kms:DescribeKey",
    "kms:Encrypt",
    "kms:GenerateDataKey",
    "kms:GenerateDataKeyWithoutPlaintext",
    "kms:ReEncryptFrom",
    "kms:ReEncryptTo",
  ]

  tags = merge(var.tags, { Component = "database-backup" })
}

# ---------------------------------------------------------------------------
# Vault key
#
# A recovery point is not the cluster's snapshot moved somewhere else: it is
# re-encrypted with the VAULT's key. That makes this key, rather than the
# cluster's, the one that governs the copy of the data intended to outlive the
# cluster — including after the cluster and its key are gone. Deleting it makes
# every recovery point in the vault unreadable, which is why the deletion window
# is a deliberate input rather than a default nobody reads.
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
    sid       = "AllowTheBackupRoleToUseTheKey"
    effect    = "Allow"
    actions   = local.key_actions
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = [local.role_arn]
    }
  }

  # A backup job holds encrypted data for longer than a single API call, so it
  # works through a grant rather than a one-shot decrypt.
  statement {
    sid       = "AllowGrantsForBackupResources"
    effect    = "Allow"
    actions   = ["kms:CreateGrant", "kms:ListGrants", "kms:RevokeGrant"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = [local.role_arn]
    }
  }
}

resource "aws_kms_key" "this" {
  count = local.create_key ? 1 : 0

  description             = "Encrypts recovery points in the ${local.vault_name} vault"
  enable_key_rotation     = true
  deletion_window_in_days = var.kms_deletion_window_days
  policy                  = data.aws_iam_policy_document.kms[0].json

  tags = merge(local.tags, { Name = local.vault_name })
}

resource "aws_kms_alias" "this" {
  count = local.create_key ? 1 : 0

  name          = "alias/${local.vault_name}"
  target_key_id = aws_kms_key.this[0].key_id
}

# ---------------------------------------------------------------------------
# Vault
# ---------------------------------------------------------------------------

resource "aws_backup_vault" "this" {
  name          = local.vault_name
  kms_key_arn   = local.key_arn
  force_destroy = var.force_destroy

  tags = local.tags

  lifecycle {
    precondition {
      condition     = length(local.vault_name) >= 2 && length(local.vault_name) <= 50
      error_message = "The vault name ${local.vault_name} is ${length(local.vault_name)} characters. AWS Backup allows 2 to 50."
    }
  }
}

# Vault Lock in compliance mode cannot be undone by anyone once the grace period
# elapses, so the retention window it enforces has to cover every rule the plan
# runs. A window that excludes a rule is accepted here and rejects every backup
# job afterwards, which is a failure that arrives days later and looks like the
# schedule stopping.
resource "aws_backup_vault_lock_configuration" "this" {
  count = var.vault_lock != null ? 1 : 0

  backup_vault_name   = aws_backup_vault.this.name
  min_retention_days  = var.vault_lock.min_retention_days
  max_retention_days  = var.vault_lock.max_retention_days
  changeable_for_days = var.vault_lock.changeable_for_days

  lifecycle {
    precondition {
      condition     = alltrue([for days in local.retention_days : days >= var.vault_lock.min_retention_days && days <= var.vault_lock.max_retention_days])
      error_message = "Every rule's delete_after_days must fall inside the vault lock window ${var.vault_lock.min_retention_days}-${var.vault_lock.max_retention_days}. Declared retentions: ${join(", ", [for days in local.retention_days : tostring(days)])}."
    }
  }
}

resource "aws_backup_vault_notifications" "this" {
  count = var.notification_topic_arn != null ? 1 : 0

  backup_vault_name   = aws_backup_vault.this.name
  sns_topic_arn       = var.notification_topic_arn
  backup_vault_events = var.notification_events
}

# ---------------------------------------------------------------------------
# The role AWS Backup assumes
#
# The trust policy carries no confused-deputy condition. The guards used
# elsewhere in this repository rest on a context key the calling service is
# documented to populate, and rather than assume one here the boundary is drawn
# where it can be verified: the key policy admits this role by ARN and nothing
# else, and the selection names one cluster explicitly.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "assume_role" {
  count = local.create_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["backup.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  count = local.create_role ? 1 : 0

  name               = local.role_name
  description        = "Runs backup and restore jobs for ${var.name}"
  assume_role_policy = data.aws_iam_policy_document.assume_role[0].json

  tags = local.tags
}

resource "aws_iam_role_policy_attachment" "backup" {
  count = local.create_role ? 1 : 0

  role       = aws_iam_role.this[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup"
}

# Restore permissions are granted at deployment rather than assembled during the
# incident that needs them.
resource "aws_iam_role_policy_attachment" "restore" {
  count = local.create_role && var.grant_restore_permissions ? 1 : 0

  role       = aws_iam_role.this[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForRestores"
}

# Reading an encrypted cluster means using the cluster's key; writing the
# recovery point means using the vault's. Both are named explicitly rather than
# granted as kms:* on everything.
data "aws_iam_policy_document" "keys" {
  count = local.create_role && length(local.granted_key_arns) > 0 ? 1 : 0

  statement {
    sid       = "UseTheBackupAndSourceKeys"
    effect    = "Allow"
    actions   = local.key_actions
    resources = local.granted_key_arns
  }
}

resource "aws_iam_role_policy" "keys" {
  count = local.create_role && length(local.granted_key_arns) > 0 ? 1 : 0

  name   = "backup-keys"
  role   = aws_iam_role.this[0].id
  policy = data.aws_iam_policy_document.keys[0].json
}

# ---------------------------------------------------------------------------
# Plan and selection
# ---------------------------------------------------------------------------

resource "aws_backup_plan" "this" {
  name = local.plan_name

  dynamic "rule" {
    for_each = var.backup_rules

    content {
      rule_name         = rule.key
      target_vault_name = aws_backup_vault.this.name
      schedule          = rule.value.schedule

      # The start window measures from the scheduled time, so a job that has not
      # begun within it is skipped rather than queued indefinitely. The
      # completion window measures from the same point, which is why it has to be
      # the larger of the two.
      start_window      = rule.value.start_window_minutes
      completion_window = rule.value.completion_window_minutes

      enable_continuous_backup = rule.value.enable_continuous_backup
      recovery_point_tags      = merge(local.tags, rule.value.recovery_point_tags)

      lifecycle {
        delete_after = rule.value.delete_after_days
      }

      dynamic "copy_action" {
        for_each = local.copy_enabled ? toset(["copy"]) : toset([])

        content {
          destination_vault_arn = var.copy_destination_vault_arn

          lifecycle {
            delete_after = rule.value.copy_delete_after_days != null ? rule.value.copy_delete_after_days : rule.value.delete_after_days
          }
        }
      }
    }
  }

  tags = local.tags

  lifecycle {
    precondition {
      condition     = local.copy_enabled || length(local.rules_wanting_copy) == 0
      error_message = "These rules set copy_delete_after_days but copy_destination_vault_arn is null, so nothing would be copied: ${join(", ", local.rules_wanting_copy)}."
    }

    precondition {
      condition     = length(local.plan_name) <= 50
      error_message = "The plan name ${local.plan_name} is ${length(local.plan_name)} characters. AWS Backup allows up to 50."
    }
  }
}

resource "aws_backup_selection" "this" {
  name         = "${var.name}-cluster"
  plan_id      = aws_backup_plan.this.id
  iam_role_arn = local.role_arn

  resources = [var.cluster_arn]

  dynamic "selection_tag" {
    for_each = { for index, selection in var.selection_tags : index => selection }

    content {
      type  = upper(selection_tag.value.type)
      key   = selection_tag.value.key
      value = selection_tag.value.value
    }
  }

  depends_on = [aws_iam_role_policy_attachment.backup]
}

# ---------------------------------------------------------------------------
# Job alarms
#
# The vault notifications carry the detail of a single failed job. These carry
# the count, which is the signal that survives the notification path itself
# being what is broken. Both routes exist because a backup that silently stopped
# running looks exactly like a backup that never had anything to do.
# ---------------------------------------------------------------------------

locals {
  job_alarms = {
    "backup-jobs-failed" = {
      metric_name = "NumberOfBackupJobsFailed"
      description = "A backup job failed. The recovery point it would have produced does not exist."
    }
    "backup-jobs-expired" = {
      metric_name = "NumberOfBackupJobsExpired"
      description = "A backup job expired before it started, so its start window elapsed while the job was still waiting."
    }
    "copy-jobs-failed" = {
      metric_name = "NumberOfCopyJobsFailed"
      description = "A copy job failed, so a recovery point exists only in the vault it was taken into."
    }
    "restore-jobs-failed" = {
      metric_name = "NumberOfRestoreJobsFailed"
      description = "A restore job failed."
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "jobs" {
  for_each = var.create_job_alarms && length(var.alarm_actions) > 0 ? local.job_alarms : {}

  alarm_name        = "${var.name}-${each.key}"
  alarm_description = each.value.description

  namespace   = "AWS/Backup"
  metric_name = each.value.metric_name
  statistic   = "Sum"
  dimensions  = { BackupVaultName = aws_backup_vault.this.name }

  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  period              = var.alarm_period_seconds
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"

  alarm_actions             = var.alarm_actions
  ok_actions                = []
  insufficient_data_actions = []

  tags = local.tags
}
