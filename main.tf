locals {
  cluster_name = var.cluster_name != null ? var.cluster_name : "${var.name_prefix}-aurora"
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
