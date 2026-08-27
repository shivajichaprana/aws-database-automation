data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  is_postgres = var.engine == "aurora-postgresql"

  # PostgreSQL and MySQL differ on the default port and on which engine logs can
  # be published, so both are derived from the engine rather than asked for.
  default_port = local.is_postgres ? 5432 : 3306
  port         = var.port != null ? var.port : local.default_port

  supported_log_exports = local.is_postgres ? ["postgresql", "instance"] : ["audit", "error", "general", "slowquery", "instance", "iam-db-auth-error"]
  default_log_exports   = local.is_postgres ? ["postgresql"] : ["error", "slowquery"]
  log_exports           = var.enabled_cloudwatch_logs_exports != null ? var.enabled_cloudwatch_logs_exports : local.default_log_exports

  # A member on the db.serverless class is what makes the scaling range mean
  # anything; both directions of that pairing are checked before the cluster is
  # created.
  serverless_members = [for k, v in var.instances : k if v.instance_class == "db.serverless"]
  has_serverless     = length(local.serverless_members) > 0

  create_key = var.kms_key_arn == null && var.create_kms_key
  key_arn    = var.kms_key_arn != null ? var.kms_key_arn : (local.create_key ? aws_kms_key.this[0].arn : null)

  performance_insights_key = var.performance_insights_kms_key_arn != null ? var.performance_insights_kms_key_arn : local.key_arn

  create_monitoring_role = var.monitoring_interval > 0 && var.monitoring_role_arn == null
  monitoring_role_arn    = var.monitoring_interval == 0 ? null : (var.monitoring_role_arn != null ? var.monitoring_role_arn : aws_iam_role.monitoring[0].arn)

  tags = merge(var.tags, { Engine = var.engine })
}

# ---------------------------------------------------------------------------
# Encryption key
#
# One key covers storage, the RDS-managed master user secret and Performance
# Insights, so a single grant decision governs every copy of the data. A caller
# who wants those separated supplies their own ARNs.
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
    sid    = "AllowRdsToUseTheKey"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:DescribeKey",
      "kms:Encrypt",
      "kms:GenerateDataKey",
      "kms:GenerateDataKeyWithoutPlaintext",
      "kms:ReEncryptFrom",
      "kms:ReEncryptTo",
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["rds.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # RDS holds encrypted volumes and snapshots for longer than a single API call,
  # so it needs a grant rather than a one-shot decrypt. The grant condition keeps
  # this from becoming a general permission to hand the key to anything.
  statement {
    sid       = "AllowRdsToCreateGrantsForPersistedData"
    effect    = "Allow"
    actions   = ["kms:CreateGrant", "kms:ListGrants", "kms:RevokeGrant"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["rds.amazonaws.com"]
    }

    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    sid       = "AllowSecretsManagerToUseTheKeyForTheMasterSecret"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["secretsmanager.amazonaws.com"]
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

  description             = "Encryption at rest, master user secret and Performance Insights for ${var.name}"
  deletion_window_in_days = var.kms_deletion_window_days
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.kms[0].json

  tags = merge(local.tags, { Name = "${var.name}-database" })
}

resource "aws_kms_alias" "this" {
  count = local.create_key ? 1 : 0

  name          = "alias/${var.name}-database"
  target_key_id = aws_kms_key.this[0].key_id
}

# ---------------------------------------------------------------------------
# Placement and reachability
# ---------------------------------------------------------------------------

resource "aws_db_subnet_group" "this" {
  name        = "${var.name}-subnets"
  description = "Private subnets for ${var.name}"
  subnet_ids  = var.subnet_ids

  tags = merge(local.tags, { Name = "${var.name}-subnets" })
}

# name_prefix with create_before_destroy, because a security group attached to a
# running cluster cannot be deleted: the replacement has to exist and take over
# the attachment before the old one goes away.
resource "aws_security_group" "this" {
  name_prefix = "${var.name}-db-"
  description = "Database access for ${var.name}"
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${var.name}-db" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "from_security_groups" {
  for_each = toset(var.allowed_security_group_ids)

  security_group_id            = aws_security_group.this.id
  description                  = "Database access from ${each.value}"
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = local.port
  to_port                      = local.port

  tags = local.tags
}

resource "aws_vpc_security_group_ingress_rule" "from_cidr_blocks" {
  for_each = toset(var.allowed_cidr_blocks)

  security_group_id = aws_security_group.this.id
  description       = "Database access from ${each.value}"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = local.port
  to_port           = local.port

  tags = local.tags
}

resource "aws_vpc_security_group_egress_rule" "all" {
  count = var.allow_egress ? 1 : 0

  security_group_id = aws_security_group.this.id
  description       = "Outbound traffic from ${var.name}"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Enhanced Monitoring role
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "monitoring_assume_role" {
  count = local.create_monitoring_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "monitoring" {
  count = local.create_monitoring_role ? 1 : 0

  name_prefix        = "${substr(var.name, 0, 24)}-rds-mon-"
  description        = "Publishes Enhanced Monitoring metrics for ${var.name}"
  assume_role_policy = data.aws_iam_policy_document.monitoring_assume_role[0].json

  tags = merge(local.tags, { Name = "${var.name}-monitoring" })
}

resource "aws_iam_role_policy_attachment" "monitoring" {
  count = local.create_monitoring_role ? 1 : 0

  role       = aws_iam_role.monitoring[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# ---------------------------------------------------------------------------
# Cluster
# ---------------------------------------------------------------------------

resource "aws_rds_cluster" "this" {
  cluster_identifier = var.name

  engine         = var.engine
  engine_version = var.engine_version
  # Serverless v2 members live in a provisioned cluster; "serverless" here would
  # select the v1 model, which scales differently and cannot mix capacity types.
  engine_mode   = "provisioned"
  database_name = var.database_name
  port          = local.port

  # No password crosses this boundary. RDS generates one, stores it in Secrets
  # Manager under the key below, and rotates it on request; the configuration
  # only ever learns the secret's ARN.
  master_username               = var.master_username
  manage_master_user_password   = true
  master_user_secret_kms_key_id = local.key_arn

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.this.id]

  # Encryption at rest is settable only at creation. A null key here still
  # encrypts, using the AWS-managed RDS key; supplying or creating a customer
  # managed key is what makes the grant auditable and revocable.
  storage_encrypted = true
  kms_key_id        = local.key_arn
  storage_type      = var.storage_type

  backup_retention_period      = var.backup_retention_days
  preferred_backup_window      = var.preferred_backup_window
  preferred_maintenance_window = var.preferred_maintenance_window
  copy_tags_to_snapshot        = var.copy_tags_to_snapshot
  backtrack_window             = var.backtrack_window_seconds

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${var.name}-final"

  iam_database_authentication_enabled = var.iam_database_authentication_enabled
  enabled_cloudwatch_logs_exports     = local.log_exports

  # Only the cluster parameter group is set here. The instance parameter group is
  # attached to each member instead, because the cluster-level instance parameter
  # argument is reserved for major version upgrades and is not the general place
  # to set instance parameters.
  db_cluster_parameter_group_name = aws_rds_cluster_parameter_group.this.name

  apply_immediately           = var.apply_immediately
  allow_major_version_upgrade = var.allow_major_version_upgrade

  dynamic "serverlessv2_scaling_configuration" {
    for_each = var.serverless_v2 == null ? toset([]) : toset(["enabled"])

    content {
      min_capacity = var.serverless_v2.min_capacity
      max_capacity = var.serverless_v2.max_capacity
    }
  }

  tags = merge(local.tags, { Name = var.name })

  lifecycle {
    precondition {
      condition     = startswith(var.parameter_group_family, var.engine)
      error_message = "parameter_group_family must belong to the chosen engine: ${var.parameter_group_family} is not a ${var.engine} family."
    }

    precondition {
      condition     = length(setsubtract(local.log_exports, local.supported_log_exports)) == 0
      error_message = "enabled_cloudwatch_logs_exports contains a log ${var.engine} does not publish. Supported here: ${join(", ", local.supported_log_exports)}."
    }

    precondition {
      condition     = local.has_serverless == (var.serverless_v2 != null)
      error_message = "serverless_v2 and the db.serverless instance class go together: declare both, or neither."
    }

    precondition {
      condition     = var.backtrack_window_seconds == 0 || !local.is_postgres
      error_message = "backtrack_window_seconds is an Aurora MySQL capability. Use point-in-time restore on PostgreSQL."
    }

    precondition {
      condition = alltrue([
        for k, v in var.instances : v.availability_zone == null ? true : startswith(v.availability_zone, data.aws_region.current.name)
      ])
      error_message = "Every instance availability_zone must be in ${data.aws_region.current.name}, the region this configuration targets."
    }
  }
}

# ---------------------------------------------------------------------------
# Cluster members
# ---------------------------------------------------------------------------

resource "aws_rds_cluster_instance" "this" {
  for_each = var.instances

  identifier         = "${var.name}-${each.key}"
  cluster_identifier = aws_rds_cluster.this.id
  engine             = aws_rds_cluster.this.engine
  engine_version     = aws_rds_cluster.this.engine_version
  instance_class     = each.value.instance_class

  db_subnet_group_name    = aws_db_subnet_group.this.name
  db_parameter_group_name = aws_db_parameter_group.this.name

  # A cluster reached from the internet is not a posture this module offers.
  publicly_accessible = false

  # The lowest tier is preferred when Aurora promotes a replacement writer, so a
  # deployment that cares about failover order expresses it here.
  promotion_tier     = each.value.promotion_tier
  availability_zone  = each.value.availability_zone
  ca_cert_identifier = each.value.ca_cert_identifier

  auto_minor_version_upgrade = var.auto_minor_version_upgrade
  apply_immediately          = var.apply_immediately
  copy_tags_to_snapshot      = var.copy_tags_to_snapshot

  monitoring_interval = var.monitoring_interval
  monitoring_role_arn = local.monitoring_role_arn

  performance_insights_enabled          = var.performance_insights_enabled
  performance_insights_kms_key_id       = var.performance_insights_enabled ? local.performance_insights_key : null
  performance_insights_retention_period = var.performance_insights_enabled ? var.performance_insights_retention_days : null

  # A mixed cluster is legitimate: a provisioned writer can sit alongside
  # serverless readers, so the capacity model is checked once at the cluster
  # level rather than forced to be uniform across members.
  tags = merge(local.tags, { Name = "${var.name}-${each.key}" })
}
