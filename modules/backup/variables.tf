variable "name" {
  description = "Name prefix for the vault, the plan, the backup role and the job alarms."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$", var.name))
    error_message = "name must be 3-40 lowercase alphanumeric characters or hyphens, starting and ending alphanumeric. The cap keeps the derived vault name inside its own 50-character limit."
  }
}

variable "cluster_arn" {
  description = "Cluster the plan protects. Selection is by explicit ARN rather than by tag, so what is protected is not a function of whether a tag survived an edit elsewhere."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:rds:[a-z0-9-]+:[0-9]{12}:cluster:", var.cluster_arn))
    error_message = "cluster_arn must be an RDS cluster ARN."
  }
}

variable "backup_rules" {
  description = <<-EOT
    Rules in the plan, keyed by rule name.

    Two shipped by default and they do different jobs. The daily rule enables
    continuous backup, which is what point-in-time restore is made of and is
    bounded by the service at 35 days. The monthly rule takes an ordinary
    snapshot for the retention horizon that outlives an operational mistake.

    Cold storage is deliberately not an option here. Its tiering rules do not
    apply uniformly across resource types, and a rule that sets a transition
    which never happens is accepted at plan time and quietly does nothing, so the
    module offers only the lifecycle control whose effect is unambiguous.
  EOT
  type = map(object({
    schedule                  = string
    start_window_minutes      = optional(number, 60)
    completion_window_minutes = optional(number, 480)
    delete_after_days         = number
    enable_continuous_backup  = optional(bool, false)
    copy_delete_after_days    = optional(number)
    recovery_point_tags       = optional(map(string), {})
  }))

  default = {
    daily = {
      schedule                 = "cron(0 5 ? * * *)"
      delete_after_days        = 35
      enable_continuous_backup = true
    }
    monthly = {
      schedule                  = "cron(0 6 1 * ? *)"
      completion_window_minutes = 720
      delete_after_days         = 365
    }
  }

  validation {
    condition     = length(var.backup_rules) > 0
    error_message = "backup_rules must declare at least one rule. A plan with no rules protects nothing."
  }

  validation {
    condition     = alltrue([for key in keys(var.backup_rules) : can(regex("^[A-Za-z0-9._-]{1,50}$", key))])
    error_message = "Every backup_rules key must be 1-50 characters of letters, digits, dots, hyphens or underscores."
  }

  validation {
    condition     = alltrue([for rule in var.backup_rules : can(regex("^cron\\(.+\\)$", rule.schedule))])
    error_message = "Every backup_rules schedule must be a cron() expression. AWS Backup does not accept rate() or at()."
  }

  validation {
    condition     = alltrue([for rule in var.backup_rules : rule.start_window_minutes >= 60])
    error_message = "start_window_minutes must be at least 60. A shorter window is rejected by the service."
  }

  validation {
    condition     = alltrue([for rule in var.backup_rules : rule.completion_window_minutes > rule.start_window_minutes])
    error_message = "completion_window_minutes must exceed start_window_minutes: the completion window measures from the moment the job is scheduled, not from the moment it starts."
  }

  validation {
    condition     = alltrue([for rule in var.backup_rules : rule.delete_after_days >= 1 && rule.delete_after_days <= 36500])
    error_message = "delete_after_days must be between 1 and 36500."
  }

  validation {
    condition = alltrue([
      for rule in var.backup_rules :
      rule.enable_continuous_backup ? rule.delete_after_days <= 35 : true
    ])
    error_message = "A continuous-backup rule cannot retain for more than 35 days: that is the window point-in-time restore itself covers."
  }

  validation {
    condition     = length([for rule in var.backup_rules : rule if rule.enable_continuous_backup]) <= 1
    error_message = "At most one rule may enable continuous backup. Point-in-time recovery is a single window over the resource, not one per rule."
  }

  validation {
    condition = alltrue([
      for rule in var.backup_rules :
      rule.copy_delete_after_days == null ? true : rule.copy_delete_after_days >= 1 && rule.copy_delete_after_days <= 36500
    ])
    error_message = "copy_delete_after_days must be between 1 and 36500 when set."
  }
}

variable "copy_destination_vault_arn" {
  description = <<-EOT
    Vault the recovery points are copied into, usually in another region or
    account. Null means no copy is made.

    The destination vault is not created here. A vault in another region needs a
    provider aliased to that region, and a module cannot configure one for its
    caller without making the caller's provider set part of the module's
    contract; a vault in another account cannot be created from this account at
    all. Supplying the ARN keeps the boundary honest.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.copy_destination_vault_arn == null ? true : can(regex("^arn:aws[a-z-]*:backup:[a-z0-9-]+:[0-9]{12}:backup-vault:", var.copy_destination_vault_arn))
    error_message = "copy_destination_vault_arn must be a backup vault ARN."
  }
}

# ---------------------------------------------------------------------------
# Vault
# ---------------------------------------------------------------------------

variable "vault_name" {
  description = "Vault name. Null derives one from name."
  type        = string
  default     = null

  validation {
    condition     = var.vault_name == null ? true : can(regex("^[A-Za-z0-9_-]{2,50}$", var.vault_name))
    error_message = "vault_name may contain only letters, digits, hyphens and underscores, between 2 and 50 characters."
  }
}

variable "create_kms_key" {
  description = "Encrypt the vault with a key this module manages. A recovery point is re-encrypted with the vault's key, so this is the key that governs the copy that outlives the cluster."
  type        = bool
  default     = true
}

variable "kms_key_arn" {
  description = "Existing key to encrypt the vault with. Its policy has to admit the AWS Backup service principal."
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/", var.kms_key_arn))
    error_message = "kms_key_arn must be a KMS key ARN, not an alias."
  }
}

variable "kms_deletion_window_days" {
  description = "Waiting period before a scheduled key deletion takes effect. Deleting this key makes every recovery point in the vault unreadable."
  type        = number
  default     = 30

  validation {
    condition     = var.kms_deletion_window_days >= 7 && var.kms_deletion_window_days <= 30
    error_message = "kms_deletion_window_days must be between 7 and 30."
  }
}

variable "force_destroy" {
  description = <<-EOT
    Allow terraform destroy to delete the vault along with every recovery point
    in it.

    Off, and it stays off unless somebody decides otherwise in writing. A vault
    holding recovery points refuses to be deleted, and that refusal is the vault
    working: the backups are meant to survive the configuration that created
    them, including a destroy run against the wrong workspace.
  EOT
  type        = bool
  default     = false
}

variable "vault_lock" {
  description = <<-EOT
    Vault Lock retention window. Null leaves the vault unlocked.

    Setting changeable_for_days puts the lock into compliance mode, which becomes
    IRREVERSIBLE once that grace period elapses: after it, no principal in the
    account — including the account root and AWS Support — can shorten the
    retention, delete a recovery point early, or delete the vault. Leaving it
    null keeps the lock in governance mode, which is enforced but can be removed
    by a principal holding the permission to do so.

    min_retention_days and max_retention_days must span every rule's retention.
    A lock whose window excludes a rule does not reject the plan; it rejects
    every backup job the plan runs afterwards.
  EOT
  type = object({
    min_retention_days  = number
    max_retention_days  = number
    changeable_for_days = optional(number)
  })
  default = null

  validation {
    condition     = var.vault_lock == null ? true : var.vault_lock.min_retention_days >= 1 && var.vault_lock.min_retention_days <= 36500
    error_message = "vault_lock.min_retention_days must be between 1 and 36500."
  }

  validation {
    condition     = var.vault_lock == null ? true : var.vault_lock.max_retention_days >= var.vault_lock.min_retention_days && var.vault_lock.max_retention_days <= 36500
    error_message = "vault_lock.max_retention_days must be at least min_retention_days and no more than 36500."
  }

  validation {
    condition     = var.vault_lock == null ? true : (var.vault_lock.changeable_for_days == null ? true : var.vault_lock.changeable_for_days >= 3)
    error_message = "vault_lock.changeable_for_days must be at least 3. That grace period is the only window in which a compliance-mode lock can still be undone."
  }
}

# ---------------------------------------------------------------------------
# Permissions
# ---------------------------------------------------------------------------

variable "backup_role_arn" {
  description = "Existing role AWS Backup assumes. Null creates one."
  type        = string
  default     = null

  validation {
    condition     = var.backup_role_arn == null ? true : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/", var.backup_role_arn))
    error_message = "backup_role_arn must be an IAM role ARN."
  }
}

variable "grant_restore_permissions" {
  description = "Give the created role the managed restore policy as well as the backup policy, so a restore can be started without assembling permissions during an incident."
  type        = bool
  default     = true
}

variable "source_kms_key_arns" {
  description = <<-EOT
    Keys encrypting the resources being backed up.

    Backing up an encrypted cluster means reading data protected by the
    cluster's key, so the backup role is granted use of the keys named here. An
    empty list is correct when the resource uses an AWS managed key.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for arn in var.source_kms_key_arns : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/", arn))])
    error_message = "Every source_kms_key_arns entry must be a KMS key ARN, not an alias."
  }
}

variable "selection_tags" {
  description = "Extra tag conditions selecting further resources into the plan, on top of the cluster named by cluster_arn."
  type = list(object({
    type  = optional(string, "STRINGEQUALS")
    key   = string
    value = string
  }))
  default = []

  validation {
    condition     = alltrue([for selection in var.selection_tags : contains(["STRINGEQUALS"], upper(selection.type))])
    error_message = "selection_tags type must be STRINGEQUALS."
  }
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

variable "notification_topic_arn" {
  description = <<-EOT
    Topic AWS Backup publishes job events to. Null skips the notification
    configuration entirely rather than creating a topic here, because a database
    deployment should have one destination for everything it says.

    If the topic is encrypted, both its topic policy and its key policy have to
    admit backup.amazonaws.com. Neither omission produces an error: the
    configuration is accepted and the notifications are silently discarded.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.notification_topic_arn == null ? true : can(regex("^arn:aws[a-z-]*:sns:[a-z0-9-]+:[0-9]{12}:[A-Za-z0-9_-]+$", var.notification_topic_arn))
    error_message = "notification_topic_arn must be an SNS topic ARN."
  }
}

variable "notification_events" {
  description = "Job events published to the topic. The default is the set that means something went wrong."
  type        = list(string)
  default     = ["BACKUP_JOB_FAILED", "BACKUP_JOB_EXPIRED", "COPY_JOB_FAILED", "RESTORE_JOB_FAILED"]

  validation {
    condition = alltrue([
      for event in var.notification_events : contains([
        "BACKUP_JOB_STARTED", "BACKUP_JOB_COMPLETED", "BACKUP_JOB_SUCCESSFUL", "BACKUP_JOB_FAILED", "BACKUP_JOB_EXPIRED",
        "RESTORE_JOB_STARTED", "RESTORE_JOB_COMPLETED", "RESTORE_JOB_SUCCESSFUL", "RESTORE_JOB_FAILED",
        "COPY_JOB_STARTED", "COPY_JOB_SUCCESSFUL", "COPY_JOB_FAILED",
        "RECOVERY_POINT_MODIFIED",
      ], event)
    ])
    error_message = "notification_events contains an event AWS Backup does not publish for a vault."
  }
}

variable "create_job_alarms" {
  description = <<-EOT
    Alarm on the vault's job counts.

    This is the second of two routes. The notifications above carry the detail of
    an individual failure; these alarms carry the aggregate, and cover the case
    where the notification path itself is what is broken.
  EOT
  type        = bool
  default     = true
}

variable "alarm_actions" {
  description = "Targets notified when a job alarm fires. Usually the same topic as the notifications."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for action in var.alarm_actions : can(regex("^arn:aws[a-z-]*:", action))])
    error_message = "Every alarm_actions entry must be an ARN."
  }
}

variable "alarm_period_seconds" {
  description = "Evaluation period for the job alarms. A day by default, because backup jobs are a daily event and a shorter window is empty almost all the time."
  type        = number
  default     = 86400

  validation {
    condition     = var.alarm_period_seconds % 60 == 0 && var.alarm_period_seconds >= 60 && var.alarm_period_seconds <= 86400
    error_message = "alarm_period_seconds must be a multiple of 60 between 60 and 86400."
  }
}

variable "tags" {
  description = "Tags applied to everything this module creates."
  type        = map(string)
  default     = {}
}
