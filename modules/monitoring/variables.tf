variable "name" {
  description = "Name prefix for the alarms, the dashboard and the notification topic."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,45}[a-z0-9]$", var.name))
    error_message = "name must be 3-47 lowercase alphanumeric characters or hyphens, starting and ending alphanumeric. The cap leaves room for the longest alarm suffix inside CloudWatch's 255-character name limit."
  }
}

variable "cluster_identifier" {
  description = "Cluster the cluster-scoped alarms and the dashboard are about."
  type        = string
}

variable "instance_identifiers" {
  description = <<-EOT
    Cluster members, keyed by the short name they were declared under and valued
    with the identifier CloudWatch publishes their metrics against.

    Instance-scoped alarms are created once per entry. An empty map is legitimate
    and simply produces no instance alarms.
  EOT
  type        = map(string)
  default     = {}
}

variable "has_serverless_members" {
  description = <<-EOT
    Whether any member runs on the serverless capacity model.

    Serverless capacity metrics are only published by serverless members, so the
    alarms that read them are dropped rather than created against a metric that
    can never produce a datapoint.
  EOT
  type        = bool
  default     = false
}

variable "performance_insights_enabled" {
  description = "Whether Performance Insights is on. The alarms and dashboard widgets that read its metrics are dropped when it is not."
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Alarm surface
# ---------------------------------------------------------------------------

variable "create_alarms" {
  description = "Create the alarm set. Off leaves the topic and dashboard in place, which is useful while thresholds are being agreed."
  type        = bool
  default     = true
}

variable "alarm_thresholds" {
  description = <<-EOT
    Thresholds, keyed by alarm name, overriding or supplying the catalogue value.

    Several alarms ship without a threshold because no correct one can be stated
    without knowing the instance size or the workload. Those alarms are not
    created until a threshold is supplied here, and every one of them is listed
    in the alarms_not_created output so the gap is visible rather than silent.
  EOT
  type        = map(number)
  default     = {}
}

variable "disabled_alarms" {
  description = "Alarm names to leave uncreated. Every name must exist in the catalogue, which is checked at plan time."
  type        = set(string)
  default     = []
}

variable "alarm_period_seconds" {
  description = "Evaluation period for every alarm."
  type        = number
  default     = 300

  validation {
    condition     = contains([10, 20, 30], var.alarm_period_seconds) || (var.alarm_period_seconds % 60 == 0 && var.alarm_period_seconds >= 60 && var.alarm_period_seconds <= 86400)
    error_message = "alarm_period_seconds must be 10, 20, 30, or a multiple of 60 up to 86400. CloudWatch rejects anything else."
  }
}

variable "alarm_evaluation_periods" {
  description = "Consecutive periods a threshold has to be breached before the alarm fires. Above one, a single spike does not page."
  type        = number
  default     = 3

  validation {
    condition     = var.alarm_evaluation_periods >= 1 && var.alarm_evaluation_periods <= 288 && floor(var.alarm_evaluation_periods) == var.alarm_evaluation_periods
    error_message = "alarm_evaluation_periods must be a whole number between 1 and 288."
  }
}

variable "additional_alarm_actions" {
  description = "Extra targets notified alongside the topic, such as an existing paging integration."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.additional_alarm_actions : can(regex("^arn:aws[a-z-]*:", a))])
    error_message = "Every additional_alarm_actions entry must be an ARN."
  }
}

# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------

variable "create_dashboard" {
  description = "Create the dashboard."
  type        = bool
  default     = true
}

variable "dashboard_name" {
  description = "Dashboard name. Null derives one from name."
  type        = string
  default     = null

  validation {
    condition     = var.dashboard_name == null ? true : can(regex("^[A-Za-z0-9_-]{1,255}$", var.dashboard_name))
    error_message = "dashboard_name may contain only letters, digits, hyphens and underscores, up to 255 characters."
  }
}

variable "dashboard_period_seconds" {
  description = "Resolution of the dashboard widgets. Independent of the alarm period, because a graph is read at a different granularity from an alarm."
  type        = number
  default     = 300

  validation {
    condition     = contains([10, 20, 30], var.dashboard_period_seconds) || (var.dashboard_period_seconds % 60 == 0 && var.dashboard_period_seconds >= 60 && var.dashboard_period_seconds <= 86400)
    error_message = "dashboard_period_seconds must be 10, 20, 30, or a multiple of 60 up to 86400."
  }
}

variable "backup_vault_name" {
  description = "Vault whose job counts are graphed alongside the database. Null omits the widget rather than graphing a vault that does not exist."
  type        = string
  default     = null
}

# ---------------------------------------------------------------------------
# Notification destination
# ---------------------------------------------------------------------------

variable "sns_topic_arn" {
  description = "Existing topic to notify. Null creates one, along with the key and topic policy the publishers need."
  type        = string
  default     = null

  validation {
    condition     = var.sns_topic_arn == null ? true : can(regex("^arn:aws[a-z-]*:sns:[a-z0-9-]+:[0-9]{12}:[A-Za-z0-9_-]+$", var.sns_topic_arn))
    error_message = "sns_topic_arn must be an SNS topic ARN."
  }
}

variable "create_kms_key" {
  description = <<-EOT
    Encrypt the created topic with a key this module manages.

    A customer managed key is required rather than merely preferred here: alarm
    notifications and backup job notifications are published by service
    principals, and the AWS managed SNS key's policy cannot be edited to admit
    them. A topic encrypted with it would accept the configuration and then
    silently deliver nothing.
  EOT
  type        = bool
  default     = true
}

variable "sns_kms_key_arn" {
  description = "Existing key to encrypt the created topic with. Its policy has to admit every principal in notification_publisher_services."
  type        = string
  default     = null

  validation {
    condition     = var.sns_kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/", var.sns_kms_key_arn))
    error_message = "sns_kms_key_arn must be a KMS key ARN, not an alias."
  }
}

variable "kms_deletion_window_days" {
  description = "Waiting period before a scheduled key deletion takes effect."
  type        = number
  default     = 30

  validation {
    condition     = var.kms_deletion_window_days >= 7 && var.kms_deletion_window_days <= 30
    error_message = "kms_deletion_window_days must be between 7 and 30."
  }
}

variable "notification_publisher_services" {
  description = <<-EOT
    Service principals admitted to publish to the created topic.

    Both the topic policy and the key policy are built from this list, because a
    service needs the publish grant and the key grant and being given only one of
    them fails in a way that looks like nothing happening at all.
  EOT
  type        = list(string)
  default     = ["cloudwatch.amazonaws.com"]

  validation {
    condition     = alltrue([for s in var.notification_publisher_services : can(regex("^[a-z0-9.-]+\\.amazonaws\\.com$", s))])
    error_message = "Every notification_publisher_services entry must be an AWS service principal, such as cloudwatch.amazonaws.com."
  }
}

variable "alert_email_addresses" {
  description = "Addresses subscribed to the created topic. Each has to confirm its subscription before it receives anything."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for e in var.alert_email_addresses : can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[A-Za-z]{2,}$", e))])
    error_message = "Every alert_email_addresses entry must look like an email address."
  }
}

variable "tags" {
  description = "Tags applied to everything this module creates."
  type        = map(string)
  default     = {}
}
