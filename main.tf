locals {
  cluster_name = var.cluster_name != null ? var.cluster_name : "${var.name_prefix}-aurora"

  # Derived here rather than read back from the backup module, because the
  # dashboard graphs the vault's job counts while the vault publishes its job
  # events to the monitoring module's topic. Reading each output from the other
  # module would be a cycle; deriving the one name that both need from the same
  # input is not.
  backup_vault_name = var.enable_backup_plan ? coalesce(var.backup_vault_name, "${local.cluster_name}-backup") : null

  # CloudWatch alarms and AWS Backup both publish as service principals, and a
  # topic that does not admit one of them accepts the configuration and delivers
  # nothing. The list drives the topic policy and the key policy together.
  notification_publisher_services = compact([
    "cloudwatch.amazonaws.com",
    var.enable_backup_plan ? "backup.amazonaws.com" : "",
  ])

  alert_topic_arn = var.alert_topic_arn != null ? var.alert_topic_arn : one(module.monitoring[*].alert_topic_arn)

  # Subscriptions belong to whichever topic is created, so both address lists are
  # presented to it rather than to the module each was named after.
  alert_email_addresses = distinct(concat(var.alert_email_addresses, var.failover_drill_alert_emails))
}

module "aurora" {
  source = "./modules/aurora"

  name                   = local.cluster_name
  engine                 = var.engine
  engine_version         = var.engine_version
  parameter_group_family = var.parameter_group_family
  database_name          = var.database_name

  vpc_id                     = var.vpc_id
  subnet_ids                 = var.subnet_ids
  allowed_security_group_ids = var.allowed_security_group_ids
  allowed_cidr_blocks        = var.allowed_cidr_blocks

  instances     = var.instances
  serverless_v2 = var.serverless_v2

  kms_key_arn           = var.kms_key_arn
  backup_retention_days = var.backup_retention_days
  deletion_protection   = var.deletion_protection

  performance_insights_enabled    = var.performance_insights_enabled
  monitoring_interval             = var.monitoring_interval
  enabled_cloudwatch_logs_exports = var.enabled_cloudwatch_logs_exports

  cluster_parameters  = var.cluster_parameters
  instance_parameters = var.instance_parameters

  tags = var.default_tags
}

# The proxy is wired to the cluster's own outputs rather than to values repeated
# here, so the credential it presents, the key that guards it, and the security
# group it has to be admitted through all follow the cluster automatically.
module "proxy" {
  count  = var.enable_proxy ? 1 : 0
  source = "./modules/proxy"

  name   = "${local.cluster_name}-proxy"
  engine = var.engine

  cluster_identifier = module.aurora.cluster_identifier
  cluster_endpoint   = module.aurora.writer_endpoint
  database_name      = var.database_name

  vpc_id                     = var.vpc_id
  subnet_ids                 = var.subnet_ids
  allowed_security_group_ids = var.allowed_security_group_ids
  allowed_cidr_blocks        = var.allowed_cidr_blocks
  database_security_group_id = module.aurora.security_group_id

  database_users       = var.database_users
  require_tls          = var.proxy_require_tls
  connection_pool      = var.proxy_connection_pool
  additional_endpoints = var.proxy_additional_endpoints

  master_user_secret_arn = module.aurora.master_user_secret_arn
  secret_kms_key_arn     = module.aurora.kms_key_arn

  tags = var.default_tags
}

# A failover that has never been exercised is a claim rather than a capability.
# The drill is created by default and armed by choice: unarmed it runs every step
# except the promotion, so the mechanism is proven and the database is untouched.
module "failover_testing" {
  count  = var.enable_failover_drills ? 1 : 0
  source = "./modules/failover-testing"

  name               = local.cluster_name
  cluster_identifier = module.aurora.cluster_identifier
  cluster_arn        = module.aurora.cluster_arn

  allow_failover             = var.failover_drill_armed
  target_instance_identifier = var.failover_drill_target_instance
  schedule_expression        = var.failover_drill_schedule_expression
  failover_seconds_threshold = var.failover_seconds_threshold
  metric_namespace           = var.failover_drill_metric_namespace

  # The drill reports to the same topic as everything else when there is one, so
  # an operator subscribes once rather than per concern. With monitoring off and
  # no topic supplied this is null and the drill creates its own, unchanged.
  sns_topic_arn         = local.alert_topic_arn
  alert_email_addresses = var.failover_drill_alert_emails

  tags = var.default_tags
}

# Everything this deployment reports lands in one place: the alarms below, the
# backup job events, and the drill's own report. The dashboard is the reading
# surface for the same signals.
module "monitoring" {
  count  = var.enable_monitoring ? 1 : 0
  source = "./modules/monitoring"

  name               = local.cluster_name
  cluster_identifier = module.aurora.cluster_identifier

  instance_identifiers         = module.aurora.instance_identifiers
  has_serverless_members       = var.serverless_v2 != null
  performance_insights_enabled = var.performance_insights_enabled

  alarm_thresholds         = var.alarm_thresholds
  disabled_alarms          = var.disabled_alarms
  alarm_period_seconds     = var.alarm_period_seconds
  alarm_evaluation_periods = var.alarm_evaluation_periods
  additional_alarm_actions = var.additional_alarm_actions

  create_dashboard  = var.create_dashboard
  backup_vault_name = local.backup_vault_name

  sns_topic_arn                   = var.alert_topic_arn
  alert_email_addresses           = local.alert_email_addresses
  notification_publisher_services = local.notification_publisher_services

  tags = var.default_tags
}

# The cluster's own automated backups are point-in-time restore for the cluster
# that exists. The vault is the copy that outlives it, can be locked against
# deletion, and can be copied into another region or account.
module "backup" {
  count  = var.enable_backup_plan ? 1 : 0
  source = "./modules/backup"

  name        = local.cluster_name
  vault_name  = local.backup_vault_name
  cluster_arn = module.aurora.cluster_arn

  backup_rules               = var.backup_rules
  copy_destination_vault_arn = var.backup_copy_destination_vault_arn
  vault_lock                 = var.backup_vault_lock
  force_destroy              = var.backup_force_destroy

  # Reading an encrypted cluster means using the cluster's key, so the backup
  # role is granted exactly that key and no other.
  source_kms_key_arns = compact([module.aurora.kms_key_arn])

  notification_topic_arn = local.alert_topic_arn
  notification_events    = var.backup_notification_events
  alarm_actions          = compact(concat([local.alert_topic_arn], var.additional_alarm_actions))

  tags = var.default_tags
}
