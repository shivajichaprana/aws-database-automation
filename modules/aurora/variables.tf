# ---------------------------------------------------------------------------
# Identity and engine
# ---------------------------------------------------------------------------

variable "name" {
  description = <<-EOT
    Cluster identifier. Instance identifiers are derived from it as
    `<name>-<instance key>`, and RDS caps an identifier at 63 characters, so this
    is capped low enough that the derived names cannot overflow.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,38}[a-z0-9]$", var.name))
    error_message = "name must be 3-40 lowercase alphanumeric or hyphen characters, starting with a letter and not ending in a hyphen."
  }

  validation {
    condition     = !can(regex("--", var.name))
    error_message = "name must not contain two consecutive hyphens; RDS rejects the identifier."
  }
}

variable "engine" {
  description = "Aurora engine. Determines the default port, the default log exports, and which parameter defaults apply."
  type        = string
  default     = "aurora-postgresql"

  validation {
    condition     = contains(["aurora-postgresql", "aurora-mysql"], var.engine)
    error_message = "engine must be aurora-postgresql or aurora-mysql."
  }
}

variable "engine_version" {
  description = <<-EOT
    Engine version. A major-only value such as "16" lets AWS select the minor
    version and keeps the configuration from churning every time a minor is
    released; the version actually running is published as an output. Aurora
    MySQL versions carry the engine in the string, as in
    "8.0.mysql_aurora.3.05.2", so no numeric shape is assumed here.
  EOT
  type        = string
  default     = "16"

  validation {
    condition     = can(regex("^[0-9][0-9A-Za-z._]*$", var.engine_version))
    error_message = "engine_version must start with a digit and contain only digits, letters, dots and underscores."
  }
}

variable "parameter_group_family" {
  description = <<-EOT
    Parameter group family, such as "aurora-postgresql16" or "aurora-mysql8.0".
    Taken as an input rather than derived from the engine version: the mapping
    from version to family is not mechanical, and a wrong guess is only
    discovered at apply time.
  EOT
  type        = string
  default     = "aurora-postgresql16"

  validation {
    condition     = can(regex("^aurora-(postgresql|mysql)[0-9][0-9.]*$", var.parameter_group_family))
    error_message = "parameter_group_family must look like aurora-postgresql16 or aurora-mysql8.0."
  }
}

variable "database_name" {
  description = "Initial database created with the cluster. Leave null to create the cluster without one."
  type        = string
  default     = null

  validation {
    condition     = var.database_name == null ? true : can(regex("^[A-Za-z][A-Za-z0-9_]{0,62}$", var.database_name))
    error_message = "database_name must start with a letter and contain only letters, digits and underscores, up to 63 characters."
  }
}

variable "master_username" {
  description = <<-EOT
    Master user name. There is deliberately no matching password input: the
    password is generated and held by RDS in Secrets Manager, so no credential
    ever passes through this configuration, its plan output, or its state.
  EOT
  type        = string
  default     = "dbadmin"

  validation {
    condition     = can(regex("^[A-Za-z][A-Za-z0-9_]{0,62}$", var.master_username))
    error_message = "master_username must start with a letter and contain only letters, digits and underscores."
  }

  validation {
    condition     = !contains(["rdsadmin", "rdsrepladmin"], lower(var.master_username))
    error_message = "master_username is reserved by RDS. Choose another name."
  }
}

variable "port" {
  description = "Port the cluster listens on. Null selects the engine default: 5432 for PostgreSQL, 3306 for MySQL."
  type        = number
  default     = null

  validation {
    condition     = var.port == null ? true : (var.port >= 1150 && var.port <= 65535)
    error_message = "port must be between 1150 and 65535; RDS reserves the lower range."
  }
}

# ---------------------------------------------------------------------------
# Placement and reachability
# ---------------------------------------------------------------------------

variable "vpc_id" {
  description = "VPC the cluster's security group belongs to."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]{8,17}$", var.vpc_id))
    error_message = "vpc_id must be a VPC id such as vpc-0123456789abcdef0."
  }
}

variable "subnet_ids" {
  description = "Private subnets for the DB subnet group, in at least two Availability Zones."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "subnet_ids must list at least two subnets. A cluster with one subnet has nowhere to fail over to."
  }

  validation {
    condition     = alltrue([for s in var.subnet_ids : can(regex("^subnet-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in subnet_ids must be a subnet id such as subnet-0123456789abcdef0."
  }
}

variable "allowed_security_group_ids" {
  description = "Security groups permitted to reach the database port."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for s in var.allowed_security_group_ids : can(regex("^sg-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in allowed_security_group_ids must be a security group id such as sg-0123456789abcdef0."
  }
}

variable "allowed_cidr_blocks" {
  description = "Address ranges permitted to reach the database port. An open range is rejected."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.allowed_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Every entry in allowed_cidr_blocks must be a valid IPv4 CIDR block."
  }

  validation {
    condition     = !contains(var.allowed_cidr_blocks, "0.0.0.0/0")
    error_message = "allowed_cidr_blocks must not contain 0.0.0.0/0."
  }
}

variable "allow_egress" {
  description = <<-EOT
    Whether the cluster's security group permits outbound traffic. Off by
    default: a database answers connections, it does not open them, so an egress
    rule here buys nothing and widens what a compromised instance could reach.
    Turn it on only for a feature that genuinely calls out, such as a PostgreSQL
    extension reaching an external endpoint.
  EOT
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Topology
# ---------------------------------------------------------------------------

variable "instances" {
  description = <<-EOT
    Cluster members, keyed by a stable short name. A map rather than a count:
    the key is what ties a member to its state entry, so removing one member
    does not renumber and replace the others. The member with the lowest
    promotion tier is the one Aurora prefers when it promotes a new writer.
  EOT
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

  validation {
    condition     = length(var.instances) > 0
    error_message = "instances must declare at least one member. A cluster with no instances cannot be reached."
  }

  validation {
    condition     = alltrue([for k, _ in var.instances : can(regex("^[a-z][a-z0-9-]{0,19}$", k))])
    error_message = "Every instances key must be 1-20 lowercase alphanumeric or hyphen characters starting with a letter."
  }

  validation {
    condition     = alltrue([for _, v in var.instances : can(regex("^db\\.(serverless|[a-z0-9]+\\.[a-z0-9]+)$", v.instance_class))])
    error_message = "Every instance_class must be db.serverless or a class such as db.r6g.large."
  }

  validation {
    condition     = alltrue([for _, v in var.instances : v.promotion_tier >= 0 && v.promotion_tier <= 15])
    error_message = "promotion_tier must be between 0 and 15."
  }

  validation {
    condition     = alltrue([for _, v in var.instances : v.availability_zone == null ? true : can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9][a-z]$", v.availability_zone))])
    error_message = "availability_zone must be a zone name such as us-east-1a."
  }
}

variable "serverless_v2" {
  description = <<-EOT
    Serverless v2 capacity range, in Aurora Capacity Units. Required when any
    member uses the db.serverless class and rejected when none does, because a
    scaling range without a serverless member silently does nothing.
  EOT
  type = object({
    min_capacity = number
    max_capacity = number
  })
  default = null

  validation {
    condition     = var.serverless_v2 == null ? true : var.serverless_v2.min_capacity >= 0
    error_message = "min_capacity must be zero or greater."
  }

  validation {
    condition     = var.serverless_v2 == null ? true : var.serverless_v2.max_capacity <= 256
    error_message = "max_capacity must be 256 or less."
  }

  validation {
    condition     = var.serverless_v2 == null ? true : var.serverless_v2.min_capacity <= var.serverless_v2.max_capacity
    error_message = "min_capacity must not exceed max_capacity."
  }

  validation {
    condition = var.serverless_v2 == null ? true : alltrue([
      for c in [var.serverless_v2.min_capacity, var.serverless_v2.max_capacity] : c == floor(c * 2) / 2
    ])
    error_message = "Serverless v2 capacity is expressed in half-unit steps, such as 0.5, 1, or 16.5."
  }
}

# ---------------------------------------------------------------------------
# Encryption
# ---------------------------------------------------------------------------

variable "create_kms_key" {
  description = <<-EOT
    Whether to create a customer-managed key for storage, the master user secret
    and Performance Insights. Ignored when kms_key_arn is supplied. Note that
    encryption at rest is a create-time decision for a cluster: it cannot be
    switched on later without restoring into a new one.
  EOT
  type        = bool
  default     = true
}

variable "kms_key_arn" {
  description = "Existing key to encrypt with. Supplying one skips key creation and leaves the key policy to its owner."
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/", var.kms_key_arn))
    error_message = "kms_key_arn must be a KMS key ARN, not an alias ARN."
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

variable "performance_insights_kms_key_arn" {
  description = "Separate key for Performance Insights data. Null reuses the cluster key."
  type        = string
  default     = null

  validation {
    condition     = var.performance_insights_kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/", var.performance_insights_kms_key_arn))
    error_message = "performance_insights_kms_key_arn must be a KMS key ARN, not an alias ARN."
  }
}

# ---------------------------------------------------------------------------
# Durability and change windows
# ---------------------------------------------------------------------------

variable "backup_retention_days" {
  description = "Automated backup retention. The service ceiling is 35; anything longer belongs in a backup vault with its own lifecycle."
  type        = number
  default     = 14

  validation {
    condition     = var.backup_retention_days >= 1 && var.backup_retention_days <= 35
    error_message = "backup_retention_days must be between 1 and 35."
  }
}

variable "preferred_backup_window" {
  description = "UTC window for the automated backup, as HH:MM-HH:MM. Must not overlap the maintenance window."
  type        = string
  default     = "03:00-04:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$", var.preferred_backup_window))
    error_message = "preferred_backup_window must look like 03:00-04:00 in UTC."
  }
}

variable "preferred_maintenance_window" {
  description = "UTC window for engine maintenance, as ddd:HH:MM-ddd:HH:MM."
  type        = string
  default     = "sun:05:00-sun:06:00"

  validation {
    condition     = can(regex("^(mon|tue|wed|thu|fri|sat|sun):([01][0-9]|2[0-3]):[0-5][0-9]-(mon|tue|wed|thu|fri|sat|sun):([01][0-9]|2[0-3]):[0-5][0-9]$", var.preferred_maintenance_window))
    error_message = "preferred_maintenance_window must look like sun:05:00-sun:06:00, with lowercase weekday abbreviations."
  }
}

variable "backtrack_window_seconds" {
  description = <<-EOT
    Rewind window for Aurora MySQL, in seconds. Zero disables it. PostgreSQL has
    no equivalent, so a non-zero value there is rejected rather than ignored.
  EOT
  type        = number
  default     = 0

  validation {
    condition     = var.backtrack_window_seconds >= 0 && var.backtrack_window_seconds <= 259200
    error_message = "backtrack_window_seconds must be between 0 and 259200, which is 72 hours."
  }
}

variable "deletion_protection" {
  description = "Refuse deletion of the cluster through the API. On by default; the assumption is that the cluster holds something worth keeping."
  type        = bool
  default     = true
}

variable "skip_final_snapshot" {
  description = "Delete without taking a final snapshot. Off by default, and worth leaving off outside a scratch environment."
  type        = bool
  default     = false
}

variable "apply_immediately" {
  description = "Apply modifications at once rather than in the maintenance window. Off by default because several modifications restart the instance."
  type        = bool
  default     = false
}

variable "auto_minor_version_upgrade" {
  description = "Allow AWS to apply minor engine upgrades during the maintenance window."
  type        = bool
  default     = true
}

variable "allow_major_version_upgrade" {
  description = "Permit a major engine upgrade. Off by default: a major upgrade is a planned change with its own rehearsal, not a side effect of a plan."
  type        = bool
  default     = false
}

variable "copy_tags_to_snapshot" {
  description = "Carry cluster tags onto snapshots, so a restored snapshot is still attributable."
  type        = bool
  default     = true
}

variable "storage_type" {
  description = "Cluster storage configuration. Null selects the standard Aurora configuration; aurora-iopt1 selects I/O-Optimized."
  type        = string
  default     = null

  validation {
    condition     = var.storage_type == null ? true : contains(["aurora", "aurora-iopt1"], var.storage_type)
    error_message = "storage_type must be null, aurora, or aurora-iopt1."
  }
}

# ---------------------------------------------------------------------------
# Access control and telemetry
# ---------------------------------------------------------------------------

variable "iam_database_authentication_enabled" {
  description = "Allow database authentication with IAM credentials, so an application can connect without holding a password at all."
  type        = bool
  default     = true
}

variable "enabled_cloudwatch_logs_exports" {
  description = <<-EOT
    Engine logs published to CloudWatch Logs. Null selects the set that applies
    to the chosen engine. An export name the engine does not publish is rejected
    at plan time rather than accepted and silently ignored.
  EOT
  type        = list(string)
  default     = null
}

variable "monitoring_interval" {
  description = "Enhanced Monitoring sampling interval in seconds. Zero disables it and skips the role that goes with it."
  type        = number
  default     = 60

  validation {
    condition     = contains([0, 1, 5, 10, 15, 30, 60], var.monitoring_interval)
    error_message = "monitoring_interval must be one of 0, 1, 5, 10, 15, 30, or 60."
  }
}

variable "monitoring_role_arn" {
  description = "Existing Enhanced Monitoring role. Null creates one when monitoring is enabled."
  type        = string
  default     = null

  validation {
    condition     = var.monitoring_role_arn == null ? true : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/", var.monitoring_role_arn))
    error_message = "monitoring_role_arn must be an IAM role ARN."
  }
}

variable "performance_insights_enabled" {
  description = "Collect Performance Insights. On by default: it is the difference between knowing a query is slow and knowing which one."
  type        = bool
  default     = true
}

variable "performance_insights_retention_days" {
  description = "Performance Insights retention. The free tier is 7; longer retention is billed and must be 731 or a multiple of 31."
  type        = number
  default     = 7

  validation {
    condition     = var.performance_insights_retention_days == 7 || var.performance_insights_retention_days == 731 || (var.performance_insights_retention_days % 31 == 0 && var.performance_insights_retention_days > 0)
    error_message = "performance_insights_retention_days must be 7, 731, or a positive multiple of 31."
  }
}

# ---------------------------------------------------------------------------
# Parameters
# ---------------------------------------------------------------------------

variable "cluster_parameters" {
  description = <<-EOT
    Cluster parameter overrides, merged over the secure defaults for the engine.
    A value given here wins. apply_method defaults to pending-reboot because the
    API rejects an immediate apply for a static parameter while accepting a
    deferred apply for either kind, so the deferred form is the one that is
    always valid.
  EOT
  type = map(object({
    value        = string
    apply_method = optional(string, "pending-reboot")
  }))
  default = {}

  validation {
    condition     = alltrue([for _, v in var.cluster_parameters : contains(["immediate", "pending-reboot"], v.apply_method)])
    error_message = "apply_method must be immediate or pending-reboot."
  }
}

variable "instance_parameters" {
  description = "Instance parameter overrides, merged over the secure defaults for the engine."
  type = map(object({
    value        = string
    apply_method = optional(string, "pending-reboot")
  }))
  default = {}

  validation {
    condition     = alltrue([for _, v in var.instance_parameters : contains(["immediate", "pending-reboot"], v.apply_method)])
    error_message = "apply_method must be immediate or pending-reboot."
  }
}

variable "enable_logging_parameter_defaults" {
  description = <<-EOT
    Whether the module contributes its query-logging parameter defaults. TLS
    enforcement is not covered by this flag and is always contributed. This
    exists as an escape hatch: a parameter that a particular family does not
    recognise is rejected at apply time, and a caller needs a way to drop the
    defaults wholesale and re-add the ones their family accepts.
  EOT
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to the resources this module creates, merged with provider default tags."
  type        = map(string)
  default     = {}
}
