# ---------------------------------------------------------------------------
# Identity and target
# ---------------------------------------------------------------------------

variable "name" {
  description = <<-EOT
    Name prefix for the drill's own resources. Derived from the cluster by the
    root configuration.

    Capped at 35 characters, which is not arbitrary: the longest name derived from
    it is the schedule's IAM role, at this plus 29 characters, and IAM role names
    stop at 64. Failing here with a readable message beats failing at apply with
    a length error from a resource three levels down.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,33}[a-z0-9]$", var.name))
    error_message = "name must be 3-35 lowercase alphanumeric or hyphen characters, starting with a letter and not ending in a hyphen. The limit leaves room for the longest derived IAM role name."
  }
}

variable "cluster_identifier" {
  description = "Cluster the drill exercises."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,61}[a-z0-9]$", var.cluster_identifier))
    error_message = "cluster_identifier must be a valid RDS cluster identifier: lowercase alphanumeric or hyphen, starting with a letter."
  }
}

variable "cluster_arn" {
  description = <<-EOT
    ARN of the cluster. Used to scope the failover permission to exactly this
    cluster: FailoverDBCluster is the one mutating call the drill can make, so it
    is the one that must not be granted on a wildcard.
  EOT
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:rds:[a-z0-9-]+:[0-9]{12}:cluster:.+$", var.cluster_arn))
    error_message = "cluster_arn must be an RDS cluster ARN such as arn:aws:rds:us-east-1:123456789012:cluster:example."
  }
}

# ---------------------------------------------------------------------------
# Drill behaviour
# ---------------------------------------------------------------------------

variable "allow_failover" {
  description = <<-EOT
    Arm the drill.

    Off by default. Unarmed, every step still runs — the cluster is snapshotted,
    the safety checks are evaluated, a target is resolved and a report is
    published — and only the promotion is withheld. That is what makes it safe
    for this configuration to create the drill by default: applying it does not
    start failing over a live database, and arming it is a separate, deliberate
    change.

    The permission follows the flag. An unarmed drill's role does not carry
    rds:FailoverDBCluster at all, so an armed deployment is visible in IAM and
    not only in an environment variable.
  EOT
  type        = bool
  default     = false
}

variable "target_instance_identifier" {
  description = <<-EOT
    Member to promote. Null lets Aurora choose, which is what a real event does:
    it promotes the reader with the lowest promotion tier. Name a target when the
    point of the drill is that a particular member can take over.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.target_instance_identifier == null ? true : can(regex("^[a-z][a-z0-9-]{0,61}[a-z0-9]$", var.target_instance_identifier))
    error_message = "target_instance_identifier must be a valid RDS instance identifier: lowercase alphanumeric or hyphen, starting with a letter."
  }
}

variable "minimum_members" {
  description = <<-EOT
    Members the cluster must have before the drill will proceed. Never below two:
    FailoverDBCluster on a single-instance cluster reboots that instance, which is
    an outage with no failover in it.
  EOT
  type        = number
  default     = 2

  validation {
    condition     = var.minimum_members >= 2 && var.minimum_members <= 16 && floor(var.minimum_members) == var.minimum_members
    error_message = "minimum_members must be a whole number between 2 and 16."
  }
}

variable "poll_interval_seconds" {
  description = "Seconds between polls while waiting for the promotion to finish."
  type        = number
  default     = 15

  validation {
    condition     = var.poll_interval_seconds >= 5 && var.poll_interval_seconds <= 300 && floor(var.poll_interval_seconds) == var.poll_interval_seconds
    error_message = "poll_interval_seconds must be a whole number between 5 and 300."
  }
}

variable "max_poll_attempts" {
  description = <<-EOT
    Polls before the drill is reported as timed out. The product of this and
    poll_interval_seconds is how long the drill is willing to call a failover
    slow rather than broken.
  EOT
  type        = number
  default     = 40

  validation {
    condition     = var.max_poll_attempts >= 2 && var.max_poll_attempts <= 240 && floor(var.max_poll_attempts) == var.max_poll_attempts
    error_message = "max_poll_attempts must be a whole number between 2 and 240."
  }
}

# ---------------------------------------------------------------------------
# Schedule
# ---------------------------------------------------------------------------

variable "enable_schedule" {
  description = "Run the drill on a schedule. Turning this off leaves the state machine in place to be started by hand."
  type        = bool
  default     = true
}

variable "schedule_expression" {
  description = <<-EOT
    When the drill runs, as an EventBridge schedule expression. Evaluated in UTC.

    The default is early on a Tuesday: not a Monday, when the week's backlog is
    already competing for attention, and not a Friday, because a drill that
    uncovers something should not be uncovering it on the way into a weekend.
  EOT
  type        = string
  default     = "cron(0 3 ? * TUE *)"

  validation {
    condition     = can(regex("^(cron\\(.+\\)|rate\\([0-9]+ (minute|minutes|hour|hours|day|days)\\))$", var.schedule_expression))
    error_message = "schedule_expression must be a cron(...) or rate(N unit) expression."
  }
}

# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

variable "state_machine_timeout_seconds" {
  description = <<-EOT
    Ceiling on one drill execution. It must be comfortably longer than the poll
    budget, or the machine would time out before the poll loop could exhaust and
    the drill would be reported through the wrong path.
  EOT
  type        = number
  default     = 1800

  validation {
    condition     = var.state_machine_timeout_seconds >= 120 && var.state_machine_timeout_seconds <= 86400 && floor(var.state_machine_timeout_seconds) == var.state_machine_timeout_seconds
    error_message = "state_machine_timeout_seconds must be a whole number between 120 and 86400."
  }
}

variable "state_machine_log_level" {
  description = "Execution logging level: ALL, ERROR, FATAL or OFF."
  type        = string
  default     = "ALL"

  validation {
    condition     = contains(["ALL", "ERROR", "FATAL", "OFF"], var.state_machine_log_level)
    error_message = "state_machine_log_level must be one of ALL, ERROR, FATAL or OFF."
  }
}

variable "enable_xray_tracing" {
  description = "Trace drill executions and the function with X-Ray."
  type        = bool
  default     = true
}

variable "lambda_timeout_seconds" {
  description = "Function timeout. One step is a handful of describe calls, so this is generous rather than tight."
  type        = number
  default     = 60

  validation {
    condition     = var.lambda_timeout_seconds >= 10 && var.lambda_timeout_seconds <= 900 && floor(var.lambda_timeout_seconds) == var.lambda_timeout_seconds
    error_message = "lambda_timeout_seconds must be a whole number between 10 and 900."
  }
}

variable "lambda_memory_size" {
  description = "Function memory in MB."
  type        = number
  default     = 256

  validation {
    condition     = var.lambda_memory_size >= 128 && var.lambda_memory_size <= 10240 && var.lambda_memory_size % 64 == 0
    error_message = "lambda_memory_size must be a multiple of 64 between 128 and 10240."
  }
}

variable "lambda_role_arn" {
  description = "Existing role for the function. Null creates a scoped one."
  type        = string
  default     = null

  validation {
    condition     = var.lambda_role_arn == null ? true : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+$", var.lambda_role_arn))
    error_message = "lambda_role_arn must be an IAM role ARN such as arn:aws:iam::123456789012:role/example."
  }
}

variable "state_machine_role_arn" {
  description = "Existing role for the state machine. Null creates a scoped one."
  type        = string
  default     = null

  validation {
    condition     = var.state_machine_role_arn == null ? true : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+$", var.state_machine_role_arn))
    error_message = "state_machine_role_arn must be an IAM role ARN such as arn:aws:iam::123456789012:role/example."
  }
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

variable "log_retention_days" {
  description = "Retention for the function and execution log groups."
  type        = number
  default     = 90

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be one of the retention periods CloudWatch Logs accepts."
  }
}

variable "log_kms_key_arn" {
  description = <<-EOT
    Key encrypting the log groups. The key policy must already admit
    logs.<region>.amazonaws.com, which is why this is an input rather than a key
    the module creates: a key created here would need a grant written against a
    log group that does not exist yet.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.log_kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/.+$", var.log_kms_key_arn))
    error_message = "log_kms_key_arn must be a KMS key ARN, not an alias."
  }
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

variable "metric_namespace" {
  description = "CloudWatch namespace the drill metrics are published to."
  type        = string
  default     = "Database/FailoverDrill"

  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]{1,255}$", var.metric_namespace)) && !startswith(var.metric_namespace, "AWS/")
    error_message = "metric_namespace must be 1-255 characters of letters, digits, period, hyphen, underscore or slash, and must not start with AWS/, which is reserved."
  }
}

variable "sns_topic_arn" {
  description = "Existing topic for drill reports and alarms. Null creates one."
  type        = string
  default     = null

  validation {
    condition     = var.sns_topic_arn == null ? true : can(regex("^arn:aws[a-z-]*:sns:[a-z0-9-]+:[0-9]{12}:.+$", var.sns_topic_arn))
    error_message = "sns_topic_arn must be an SNS topic ARN."
  }
}

variable "sns_kms_key_arn" {
  description = "Key encrypting the created topic. Null uses the AWS-managed SNS key."
  type        = string
  default     = null

  validation {
    condition     = var.sns_kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/.+$", var.sns_kms_key_arn))
    error_message = "sns_kms_key_arn must be a KMS key ARN, not an alias."
  }
}

variable "alert_email_addresses" {
  description = "Addresses subscribed to the created topic. Each has to confirm before it receives anything."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.alert_email_addresses : can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[A-Za-z]{2,}$", a))])
    error_message = "Every entry in alert_email_addresses must be an email address."
  }
}

# ---------------------------------------------------------------------------
# Alarms
# ---------------------------------------------------------------------------

variable "create_alarms" {
  description = "Create the alarms covering drill outcomes and the orchestration itself."
  type        = bool
  default     = true
}

variable "failover_seconds_threshold" {
  description = <<-EOT
    Control-plane recovery, in seconds, above which a successful drill is still
    worth a page. This is the number the drill exists to produce: whether the
    cluster fails over is the easy half, and how long it takes is the half that
    decides whether the application survives it.
  EOT
  type        = number
  default     = 120

  validation {
    condition     = var.failover_seconds_threshold >= 10 && var.failover_seconds_threshold <= 3600
    error_message = "failover_seconds_threshold must be between 10 and 3600 seconds."
  }
}

variable "alarm_period_seconds" {
  description = <<-EOT
    Evaluation period for the drill alarms.

    A CloudWatch alarm's period is capped at 86400 seconds, so a weekly drill's
    single datapoint is collected into one daily bucket and the alarm returns to
    OK the following day. Detecting that the schedule itself stopped firing is
    not something an alarm inside the drill can do; see the module README.
  EOT
  type        = number
  default     = 86400

  validation {
    condition     = var.alarm_period_seconds >= 60 && var.alarm_period_seconds <= 86400 && var.alarm_period_seconds % 60 == 0
    error_message = "alarm_period_seconds must be a multiple of 60, no greater than 86400, which is the largest period an alarm accepts."
  }
}

variable "additional_alarm_actions" {
  description = "Extra targets notified by every alarm, alongside the topic."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.additional_alarm_actions : can(regex("^arn:aws[a-z-]*:[a-z0-9-]+:[a-z0-9-]*:[0-9]{12}:.+$", a))])
    error_message = "Every entry in additional_alarm_actions must be an ARN."
  }
}

variable "tags" {
  description = "Tags applied to every resource this module creates."
  type        = map(string)
  default     = {}
}

variable "create_kms_key" {
  description = <<-EOT
    Create a customer-managed key for the drill's topic.

    On rather than off, and for a specific reason: CloudWatch alarms publish to
    this topic, and an alarm cannot publish through the AWS-managed SNS key —
    that key's policy cannot be edited to admit cloudwatch.amazonaws.com, so the
    notification fails with an access denial while the alarm still changes state.
    A topic that looks encrypted and silently loses its alarm notifications is
    worse than either alternative, so the module creates a key it can grant.

    Turning this off with no key supplied leaves the topic unencrypted, which is
    a deliberate choice rather than an accident.
  EOT
  type        = bool
  default     = true
}
