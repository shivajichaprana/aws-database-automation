variable "aws_region" {
  description = "Region the database platform is deployed into."
  type        = string
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a region code such as us-east-1 or eu-west-2."
  }
}

variable "name_prefix" {
  description = <<-EOT
    Prefix applied to every resource name. Database identifiers are limited to 63
    characters, and this prefix is combined with a cluster name and an instance
    suffix, so it is capped well below that limit.
  EOT
  type        = string
  default     = "data-platform"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,24}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 3-26 lowercase alphanumeric or hyphen characters, starting with a letter and not ending in a hyphen."
  }
}

variable "default_tags" {
  description = "Tags applied to every resource the provider creates."
  type        = map(string)
  default = {
    ManagedBy = "terraform"
    Component = "database-platform"
  }
}

variable "vpc_id" {
  description = "VPC the cluster is placed in. Aurora is never given a public endpoint by this configuration."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]{8,17}$", var.vpc_id))
    error_message = "vpc_id must be a VPC id such as vpc-0123456789abcdef0."
  }
}

variable "subnet_ids" {
  description = <<-EOT
    Private subnets for the DB subnet group. Aurora requires subnets in at least
    two Availability Zones because a failover has to have somewhere to fail over
    to; a single-subnet group is rejected by the service, so it is rejected here
    with a readable message instead.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "subnet_ids must list at least two subnets, in different Availability Zones."
  }

  validation {
    condition     = alltrue([for s in var.subnet_ids : can(regex("^subnet-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in subnet_ids must be a subnet id such as subnet-0123456789abcdef0."
  }
}

variable "allowed_security_group_ids" {
  description = <<-EOT
    Security groups permitted to reach the database port. Referencing the client's
    security group rather than its address range is the preferred form: it keeps
    working when the client is replaced or rescheduled onto a different address.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for s in var.allowed_security_group_ids : can(regex("^sg-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in allowed_security_group_ids must be a security group id such as sg-0123456789abcdef0."
  }
}

variable "allowed_cidr_blocks" {
  description = <<-EOT
    Address ranges permitted to reach the database port, for clients that have no
    security group to reference — a peered network or an on-premises range. An
    open range is rejected: a database reachable from anywhere inside the network
    is a finding, and one reachable from 0.0.0.0/0 is an incident.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.allowed_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Every entry in allowed_cidr_blocks must be a valid IPv4 CIDR block."
  }

  validation {
    condition     = !contains(var.allowed_cidr_blocks, "0.0.0.0/0")
    error_message = "allowed_cidr_blocks must not contain 0.0.0.0/0. Reference the client's security group instead, or name the specific range."
  }
}

# ---------------------------------------------------------------------------
# Cluster shape
# ---------------------------------------------------------------------------

variable "cluster_name" {
  description = "Cluster name. Null derives it from name_prefix."
  type        = string
  default     = null

  validation {
    condition     = var.cluster_name == null ? true : can(regex("^[a-z][a-z0-9-]{1,38}[a-z0-9]$", var.cluster_name))
    error_message = "cluster_name must be 3-40 lowercase alphanumeric or hyphen characters, starting with a letter and not ending in a hyphen."
  }
}

variable "engine" {
  description = "Aurora engine: aurora-postgresql or aurora-mysql."
  type        = string
  default     = "aurora-postgresql"

  validation {
    condition     = contains(["aurora-postgresql", "aurora-mysql"], var.engine)
    error_message = "engine must be aurora-postgresql or aurora-mysql."
  }
}

variable "engine_version" {
  description = "Engine version. A major-only value lets AWS pick the minor release."
  type        = string
  default     = "16"
}

variable "parameter_group_family" {
  description = "Parameter group family matching the engine version, such as aurora-postgresql16."
  type        = string
  default     = "aurora-postgresql16"
}

variable "database_name" {
  description = "Initial database created with the cluster, or null for none."
  type        = string
  default     = "appdata"
}

variable "instances" {
  description = "Cluster members, keyed by a stable short name."
  type = map(object({
    instance_class     = string
    promotion_tier     = optional(number, 1)
    availability_zone  = optional(string)
    ca_cert_identifier = optional(string)
  }))
  default = {
    writer  = { instance_class = "db.r6g.large", promotion_tier = 0 }
    reader1 = { instance_class = "db.r6g.large", promotion_tier = 1 }
  }
}

variable "serverless_v2" {
  description = "Serverless v2 capacity range, used when members run on the db.serverless class."
  type = object({
    min_capacity = number
    max_capacity = number
  })
  default = null
}

variable "kms_key_arn" {
  description = "Existing key to encrypt the cluster with. Null creates one."
  type        = string
  default     = null
}

variable "backup_retention_days" {
  description = "Automated backup retention, between 1 and 35."
  type        = number
  default     = 14
}

variable "deletion_protection" {
  description = "Refuse deletion of the cluster through the API."
  type        = bool
  default     = true
}

variable "performance_insights_enabled" {
  description = "Collect Performance Insights on every member."
  type        = bool
  default     = true
}

variable "monitoring_interval" {
  description = "Enhanced Monitoring sampling interval in seconds; zero disables it."
  type        = number
  default     = 60
}

variable "enabled_cloudwatch_logs_exports" {
  description = "Engine logs published to CloudWatch Logs. Null selects the set that applies to the engine."
  type        = list(string)
  default     = null
}

variable "cluster_parameters" {
  description = "Cluster parameter overrides, merged over the module's secure defaults."
  type = map(object({
    value        = string
    apply_method = optional(string, "pending-reboot")
  }))
  default = {}
}

variable "instance_parameters" {
  description = "Instance parameter overrides for every member."
  type = map(object({
    value        = string
    apply_method = optional(string, "pending-reboot")
  }))
  default = {}
}

# ---------------------------------------------------------------------------
# Connection management
# ---------------------------------------------------------------------------

variable "enable_proxy" {
  description = <<-EOT
    Place an RDS Proxy in front of the cluster.

    Off by default, and deliberately so: a proxy needs at least one application
    user to hold a credential for, and this configuration will not invent one.
    Declare `database_users` and turn this on together.
  EOT
  type        = bool
  default     = false
}

variable "database_users" {
  description = "Application users the proxy authenticates as, keyed by a stable short name. See modules/proxy for the shape and the rules."
  type = map(object({
    username                     = string
    secret_arn                   = optional(string)
    description                  = optional(string)
    database_name                = optional(string)
    iam_auth                     = optional(bool, true)
    seeded_out_of_band           = optional(bool, false)
    rotation_lambda_arn          = optional(string)
    rotation_days                = optional(number)
    rotation_schedule_expression = optional(string)
    rotation_duration            = optional(string)
  }))
  default = {}
}

variable "proxy_require_tls" {
  description = "Refuse plaintext client connections to the proxy."
  type        = bool
  default     = true
}

variable "proxy_connection_pool" {
  description = "How the proxy shares database connections between clients."
  type = object({
    max_connections_percent      = optional(number, 100)
    max_idle_connections_percent = optional(number, 50)
    connection_borrow_timeout    = optional(number, 120)
    session_pinning_filters      = optional(list(string), [])
    init_query                   = optional(string)
  })
  default = {}
}

variable "proxy_additional_endpoints" {
  description = "Extra proxy endpoints, keyed by endpoint name. A READ_ONLY endpoint keeps reporting traffic off the writer."
  type = map(object({
    target_role = optional(string, "READ_ONLY")
  }))
  default = {}
}

# ---------------------------------------------------------------------------
# Failover drills
# ---------------------------------------------------------------------------

variable "enable_failover_drills" {
  description = <<-EOT
    Create the scheduled failover drill.

    On by default, which is safe because the drill ships unarmed: it snapshots
    the cluster, evaluates its safety checks, resolves a promotion target and
    publishes a report, and withholds only the promotion itself. Arming it is a
    separate decision — see failover_drill_armed.
  EOT
  type        = bool
  default     = true
}

variable "failover_drill_armed" {
  description = <<-EOT
    Let the drill actually promote a reader.

    Off by default. A configuration that begins failing over a live database the
    moment it is applied is not one anybody should have to read carefully to be
    safe from, so the promotion is opt-in and the permission to perform it is
    granted only when this is set.
  EOT
  type        = bool
  default     = false
}

variable "failover_drill_schedule_expression" {
  description = "When the drill runs, in UTC. See modules/failover-testing for why the default is a Tuesday."
  type        = string
  default     = "cron(0 3 ? * TUE *)"
}

variable "failover_drill_target_instance" {
  description = "Member the drill promotes. Null lets Aurora choose by promotion tier, which is what a real event does."
  type        = string
  default     = null
}

variable "failover_seconds_threshold" {
  description = "Control-plane recovery, in seconds, above which a successful drill is still worth a page."
  type        = number
  default     = 120
}

variable "failover_drill_metric_namespace" {
  description = "CloudWatch namespace the drill metrics are published to."
  type        = string
  default     = "Database/FailoverDrill"
}

variable "failover_drill_alert_emails" {
  description = "Addresses subscribed to the drill's topic. Each has to confirm the subscription before it receives anything."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Alerting
# ---------------------------------------------------------------------------

variable "alert_topic_arn" {
  description = <<-EOT
    One destination for everything this deployment has to say.

    Null lets the monitoring module create a topic, encrypted with a key whose
    policy admits the services that publish to it, and points the backup
    notifications and the drill at the same topic. Supplying an existing topic
    routes all three there instead — in which case its topic policy and, if it is
    encrypted, its key policy have to admit cloudwatch.amazonaws.com and
    backup.amazonaws.com, because neither omission produces an error.
  EOT
  type        = string
  default     = null
}

variable "alert_email_addresses" {
  description = "Addresses subscribed to the created topic. Each has to confirm its subscription before it receives anything."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Monitoring
# ---------------------------------------------------------------------------

variable "enable_monitoring" {
  description = "Create the alarm set, the dashboard and the alert topic."
  type        = bool
  default     = true
}

variable "alarm_thresholds" {
  description = <<-EOT
    Thresholds keyed by alarm name.

    Some alarms have no shipped default because no correct one exists without
    knowing the instance size or the workload, and they are not created until a
    threshold appears here. Read the alarms_not_created output after the first
    apply to see which ones those are.
  EOT
  type        = map(number)
  default     = {}
}

variable "disabled_alarms" {
  description = "Alarm names to leave uncreated. Names are checked against the catalogue at plan time."
  type        = set(string)
  default     = []
}

variable "alarm_evaluation_periods" {
  description = "Consecutive periods a threshold has to be breached before an alarm fires."
  type        = number
  default     = 3
}

variable "alarm_period_seconds" {
  description = "Evaluation period for the database alarms."
  type        = number
  default     = 300
}

variable "create_dashboard" {
  description = "Create the dashboard covering the cluster, its members, database load and backup jobs."
  type        = bool
  default     = true
}

variable "additional_alarm_actions" {
  description = "Extra targets notified alongside the topic, such as an existing paging integration."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Backups
# ---------------------------------------------------------------------------

variable "enable_backup_plan" {
  description = <<-EOT
    Protect the cluster with AWS Backup in addition to its own automated
    backups.

    On by default, because the two are not the same thing. The cluster's
    automated backups give point-in-time restore and are deleted with the
    cluster, so they answer "undo the last few hours" and not "the cluster was
    deleted" or "we have to produce last March". A vault outlives the cluster,
    can be locked against deletion, and can be copied elsewhere.

    A vault holding recovery points refuses to be deleted, so a destroy run leaves
    it behind unless backup_force_destroy says otherwise. That refusal is the
    vault working.
  EOT
  type        = bool
  default     = true
}

variable "backup_vault_name" {
  description = "Vault name. Null derives one from the cluster name."
  type        = string
  default     = null
}

variable "backup_rules" {
  description = "Rules in the plan, keyed by rule name. Null keeps the module's own pair: a daily continuous-backup rule and a monthly snapshot."
  type = map(object({
    schedule                  = string
    start_window_minutes      = optional(number, 60)
    completion_window_minutes = optional(number, 480)
    delete_after_days         = number
    enable_continuous_backup  = optional(bool, false)
    copy_delete_after_days    = optional(number)
    recovery_point_tags       = optional(map(string), {})
  }))
  default = null
}

variable "backup_copy_destination_vault_arn" {
  description = "Vault in another region or account that every recovery point is copied into. Null makes no copy. The destination vault is not created here."
  type        = string
  default     = null
}

variable "backup_vault_lock" {
  description = <<-EOT
    Retention lock on the vault. Null leaves it unlocked.

    Setting changeable_for_days selects compliance mode, which is irreversible
    once that grace period elapses — no principal in the account can then shorten
    retention, delete a recovery point early, or delete the vault. Leave it
    unset for governance mode, which is enforced but removable.
  EOT
  type = object({
    min_retention_days  = number
    max_retention_days  = number
    changeable_for_days = optional(number)
  })
  default = null
}

variable "backup_force_destroy" {
  description = "Let terraform destroy delete the vault along with its recovery points. Off, deliberately."
  type        = bool
  default     = false
}

variable "backup_notification_events" {
  description = "Job events published to the alert topic."
  type        = list(string)
  default     = ["BACKUP_JOB_FAILED", "BACKUP_JOB_EXPIRED", "COPY_JOB_FAILED", "RESTORE_JOB_FAILED"]
}
