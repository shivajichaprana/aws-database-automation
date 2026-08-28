variable "name" {
  description = <<-EOT
    Proxy name. It becomes part of the endpoint hostname and of every IAM
    resource this module creates, so it is validated to the shape RDS accepts
    rather than left to fail at apply.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,61}[a-z0-9]$", var.name))
    error_message = "name must be 3-63 lowercase alphanumeric or hyphen characters, starting with a letter and not ending in a hyphen."
  }

  validation {
    condition     = !can(regex("--", var.name))
    error_message = "name must not contain two consecutive hyphens; RDS rejects the identifier."
  }
}

variable "engine" {
  description = "Engine of the cluster behind the proxy: aurora-postgresql or aurora-mysql."
  type        = string
  default     = "aurora-postgresql"

  validation {
    condition     = contains(["aurora-postgresql", "aurora-mysql"], var.engine)
    error_message = "engine must be aurora-postgresql or aurora-mysql."
  }
}

variable "cluster_identifier" {
  description = "Aurora cluster registered as the proxy's target."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,62}$", var.cluster_identifier))
    error_message = "cluster_identifier must be a cluster name of up to 63 lowercase alphanumeric or hyphen characters."
  }
}

variable "cluster_endpoint" {
  description = <<-EOT
    Writer endpoint of the cluster. It is written into the connection metadata of
    any secret this module creates, so the rotation function knows where to
    connect. Required only when the module creates a secret.
  EOT
  type        = string
  default     = null
}

variable "database_name" {
  description = "Default database recorded in created secrets, unless a user overrides it."
  type        = string
  default     = null
}

variable "database_port" {
  description = "Port the cluster listens on. Null derives it from the engine."
  type        = number
  default     = null

  validation {
    condition     = var.database_port == null ? true : (var.database_port >= 1150 && var.database_port <= 65535)
    error_message = "database_port must be between 1150 and 65535; RDS reserves the ports below that."
  }
}

# ---------------------------------------------------------------------------
# Placement and reachability
# ---------------------------------------------------------------------------

variable "vpc_id" {
  description = "VPC the proxy is placed in. It is never given a public endpoint."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]{8,17}$", var.vpc_id))
    error_message = "vpc_id must be a VPC id such as vpc-0123456789abcdef0."
  }
}

variable "subnet_ids" {
  description = <<-EOT
    Private subnets the proxy places its network interfaces in. At least two are
    required: the proxy is the thing every client now depends on, so putting it
    in one Availability Zone would hand a regional cluster a zonal failure mode.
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
  description = "Security groups permitted to reach the proxy. Clients now connect here rather than to the cluster."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for s in var.allowed_security_group_ids : can(regex("^sg-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in allowed_security_group_ids must be a security group id such as sg-0123456789abcdef0."
  }
}

variable "allowed_cidr_blocks" {
  description = "Address ranges permitted to reach the proxy, for clients with no security group to reference."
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

variable "database_security_group_id" {
  description = <<-EOT
    Security group guarding the cluster. Supplying it lets the module open the
    one path that is easy to forget: a client's rule admits the CLIENT, but once
    a proxy sits in between it is the PROXY that opens the database connection,
    so the cluster has to admit the proxy instead.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.database_security_group_id == null ? true : can(regex("^sg-[0-9a-f]{8,17}$", var.database_security_group_id))
    error_message = "database_security_group_id must be a security group id such as sg-0123456789abcdef0."
  }
}

variable "manage_database_ingress_rule" {
  description = "Add the proxy-to-cluster ingress rule on the database security group. Set false to manage that rule elsewhere."
  type        = bool
  default     = true
}

variable "database_egress_cidr_blocks" {
  description = <<-EOT
    Address ranges the proxy may open connections to, for a cluster whose
    security group is managed elsewhere. Prefer database_security_group_id: it
    keeps working when the cluster's addresses change.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.database_egress_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Every entry in database_egress_cidr_blocks must be a valid IPv4 CIDR block."
  }
}

# ---------------------------------------------------------------------------
# Database users
#
# One entry per application identity the proxy holds a credential for. A user
# that names an existing secret uses it as-is; a user that does not gets a secret
# created here, deliberately without a password in it (see secrets.tf).
# ---------------------------------------------------------------------------

variable "database_users" {
  description = <<-EOT
    Application users the proxy authenticates as, keyed by a stable short name.

    Supply `secret_arn` to use a secret you already own. Omit it and the module
    creates the secret, in which case the user must either declare
    `rotation_lambda_arn` — rotation is what puts the first password in — or set
    `seeded_out_of_band` to acknowledge that something else will.
  EOT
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

  validation {
    condition     = length(var.database_users) > 0
    error_message = "database_users must declare at least one user; a proxy with no credential to present cannot connect to anything."
  }

  validation {
    condition     = alltrue([for k, v in var.database_users : can(regex("^[a-z][a-z0-9-]{0,30}$", k))])
    error_message = "Every database_users key must be 1-31 lowercase alphanumeric or hyphen characters starting with a letter; the key names IAM and Secrets Manager resources."
  }

  validation {
    condition     = alltrue([for k, v in var.database_users : can(regex("^[A-Za-z_][A-Za-z0-9_$-]{0,62}$", v.username))])
    error_message = "Every database_users username must be a database role name of up to 63 characters, starting with a letter or underscore."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.secret_arn == null ? true : can(regex("^arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+$", v.secret_arn))
    ])
    error_message = "Every database_users secret_arn must be a Secrets Manager secret ARN."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.rotation_lambda_arn == null ? true : can(regex("^arn:aws[a-z-]*:lambda:[a-z0-9-]+:[0-9]{12}:function:.+$", v.rotation_lambda_arn))
    ])
    error_message = "Every database_users rotation_lambda_arn must be a Lambda function ARN."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.rotation_days == null ? true : (v.rotation_days >= 1 && v.rotation_days <= 365)
    ])
    error_message = "Every database_users rotation_days must be between 1 and 365."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.rotation_schedule_expression == null ? true : can(regex("^(rate|cron)\\(.+\\)$", v.rotation_schedule_expression))
    ])
    error_message = "Every database_users rotation_schedule_expression must be a rate(...) or cron(...) expression."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.rotation_duration == null ? true : can(regex("^[1-9]h$|^[1-9][0-9]h$", v.rotation_duration))
    ])
    error_message = "Every database_users rotation_duration must be a whole number of hours, such as 2h."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.rotation_days == null || v.rotation_schedule_expression == null
    ])
    error_message = "A database_users entry sets rotation_days or rotation_schedule_expression, not both; Secrets Manager accepts one rotation schedule."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      (v.rotation_days == null && v.rotation_schedule_expression == null && v.rotation_duration == null) || v.rotation_lambda_arn != null
    ])
    error_message = "A database_users entry with a rotation schedule must also declare rotation_lambda_arn; a schedule with nothing to run rotates nothing."
  }

  validation {
    condition = alltrue([
      for k, v in var.database_users :
      v.secret_arn != null || v.rotation_lambda_arn != null || v.seeded_out_of_band
    ])
    error_message = "A database_users entry without secret_arn gets a secret created without a password. Declare rotation_lambda_arn so rotation sets one, or set seeded_out_of_band to acknowledge that something else will."
  }
}

# ---------------------------------------------------------------------------
# Proxy behaviour
# ---------------------------------------------------------------------------

variable "require_tls" {
  description = <<-EOT
    Refuse plaintext connections from clients. This is a separate decision from
    the TLS the cluster enforces: a client talks TLS to the proxy, and the proxy
    talks TLS to the cluster, so both ends have to be required independently.
  EOT
  type        = bool
  default     = true
}

variable "idle_client_timeout_seconds" {
  description = <<-EOT
    How long a client connection may sit idle before the proxy closes it. Lower
    than the default returns pooled connections sooner; higher keeps a chatty
    client from reconnecting constantly.
  EOT
  type        = number
  default     = 1800

  validation {
    condition     = var.idle_client_timeout_seconds >= 1 && var.idle_client_timeout_seconds <= 28800
    error_message = "idle_client_timeout_seconds must be between 1 second and 28800 seconds (8 hours)."
  }
}

variable "debug_logging" {
  description = <<-EOT
    Write the SQL the proxy handles to CloudWatch Logs. Off, because those
    statements contain query text and therefore data; turn it on for a
    troubleshooting window and turn it back off.
  EOT
  type        = bool
  default     = false
}

variable "connection_pool" {
  description = <<-EOT
    How the proxy shares database connections between clients.

    `max_connections_percent` is the share of the cluster's connection limit the
    proxy may take; `max_idle_connections_percent` is how much of that it keeps
    warm. `connection_borrow_timeout` is how long a client waits for a
    connection before the proxy gives up rather than queueing indefinitely.
  EOT
  type = object({
    max_connections_percent      = optional(number, 100)
    max_idle_connections_percent = optional(number, 50)
    connection_borrow_timeout    = optional(number, 120)
    session_pinning_filters      = optional(list(string), [])
    init_query                   = optional(string)
  })
  default = {}

  validation {
    condition     = var.connection_pool.max_connections_percent >= 1 && var.connection_pool.max_connections_percent <= 100
    error_message = "connection_pool.max_connections_percent must be between 1 and 100."
  }

  validation {
    condition     = var.connection_pool.max_idle_connections_percent >= 0 && var.connection_pool.max_idle_connections_percent <= 100
    error_message = "connection_pool.max_idle_connections_percent must be between 0 and 100."
  }

  validation {
    condition     = var.connection_pool.max_idle_connections_percent <= var.connection_pool.max_connections_percent
    error_message = "connection_pool.max_idle_connections_percent cannot exceed max_connections_percent: the proxy cannot keep more connections warm than it is allowed to open."
  }

  validation {
    condition     = var.connection_pool.connection_borrow_timeout >= 0 && var.connection_pool.connection_borrow_timeout <= 300
    error_message = "connection_pool.connection_borrow_timeout must be between 0 and 300 seconds."
  }

  validation {
    condition     = length(setsubtract(var.connection_pool.session_pinning_filters, ["EXCLUDE_VARIABLE_SETS"])) == 0
    error_message = "connection_pool.session_pinning_filters accepts only EXCLUDE_VARIABLE_SETS."
  }
}

variable "additional_endpoints" {
  description = <<-EOT
    Extra proxy endpoints, keyed by endpoint name. A READ_ONLY endpoint sends
    traffic to the cluster's readers, which is how reporting traffic is kept off
    the writer without every caller having to know which host is which.
  EOT
  type = map(object({
    target_role = optional(string, "READ_ONLY")
  }))
  default = {}

  validation {
    condition     = alltrue([for k, v in var.additional_endpoints : can(regex("^[a-z][a-z0-9-]{0,62}$", k))])
    error_message = "Every additional_endpoints key must be up to 63 lowercase alphanumeric or hyphen characters starting with a letter."
  }

  validation {
    condition     = !contains(keys(var.additional_endpoints), "default")
    error_message = "additional_endpoints must not be named default; that name belongs to the proxy's own read/write endpoint."
  }

  validation {
    condition     = alltrue([for k, v in var.additional_endpoints : contains(["READ_ONLY", "READ_WRITE"], v.target_role)])
    error_message = "Every additional_endpoints target_role must be READ_ONLY or READ_WRITE."
  }
}

# ---------------------------------------------------------------------------
# Identity and secrets
# ---------------------------------------------------------------------------

variable "proxy_role_arn" {
  description = "Existing role the proxy assumes to read its secrets. Null creates one scoped to exactly the secrets declared here."
  type        = string
  default     = null

  validation {
    condition     = var.proxy_role_arn == null ? true : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+$", var.proxy_role_arn))
    error_message = "proxy_role_arn must be an IAM role ARN."
  }
}

variable "master_user_secret_arn" {
  description = <<-EOT
    ARN of the cluster's master credential. Recorded as `masterarn` in any secret
    this module creates, because the rotation strategy that can give a
    passwordless secret its first password is the one that logs in as the master
    to set it. Required only when the module creates a secret.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.master_user_secret_arn == null ? true : can(regex("^arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+$", var.master_user_secret_arn))
    error_message = "master_user_secret_arn must be a Secrets Manager secret ARN."
  }
}

variable "secret_kms_key_arn" {
  description = "Key encrypting secrets this module creates. Null uses the AWS-managed Secrets Manager key."
  type        = string
  default     = null

  validation {
    condition     = var.secret_kms_key_arn == null ? true : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/.+$", var.secret_kms_key_arn))
    error_message = "secret_kms_key_arn must be a KMS key ARN, not an alias."
  }
}

variable "additional_secret_kms_key_arns" {
  description = <<-EOT
    Keys guarding secrets supplied through `database_users`, so the proxy's role
    can decrypt them. Not needed for secrets on the AWS-managed Secrets Manager
    key, which grants use through the service rather than through the key policy.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.additional_secret_kms_key_arns : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/.+$", a))])
    error_message = "Every entry in additional_secret_kms_key_arns must be a KMS key ARN, not an alias."
  }
}

variable "secret_recovery_window_days" {
  description = <<-EOT
    Days a deleted secret stays recoverable. Zero deletes immediately and is
    accepted only because a rebuilt environment cannot reuse a name still held by
    a scheduled deletion.
  EOT
  type        = number
  default     = 30

  validation {
    condition     = var.secret_recovery_window_days == 0 || (var.secret_recovery_window_days >= 7 && var.secret_recovery_window_days <= 30)
    error_message = "secret_recovery_window_days must be 0, or between 7 and 30; Secrets Manager accepts nothing in between."
  }
}

variable "create_iam_auth_policy" {
  description = <<-EOT
    Create the managed policy granting rds-db:connect through this proxy. The
    policy is created but attached to nothing, so granting it stays a deliberate
    act rather than a side effect of building the proxy.
  EOT
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to every resource this module creates."
  type        = map(string)
  default     = {}
}
