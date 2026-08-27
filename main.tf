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
