# Parameter groups carry the settings a client cannot opt out of. Enforcing TLS
# here rather than in each application's connection string is the point: it
# covers every client, including the ones written before anyone required it.
#
# Two properties of these resources shape how they are declared:
#
#   * apply_method is pending-reboot throughout. The API rejects an immediate
#     apply for a static parameter but accepts a deferred apply for either kind,
#     so the deferred form is the one that is always valid. A caller who knows a
#     parameter is dynamic can override the method per parameter.
#
#   * name_prefix with create_before_destroy, because changing the family
#     replaces the group, and a group attached to a running cluster cannot be
#     deleted. The replacement has to exist and be adopted before the old one is
#     removed.
#
# The module's own defaults are set at cluster level for both engines. Aurora
# exposes these settings in the cluster group, and keeping them in one place
# means a member added later inherits them rather than starting unconfigured.

locals {
  # Enforced regardless of the logging defaults flag: refusing plaintext
  # connections is the security control this module exists to guarantee.
  tls_parameters = local.is_postgres ? {
    "rds.force_ssl" = { value = "1", apply_method = "pending-reboot" }
    } : {
    "require_secure_transport" = { value = "ON", apply_method = "pending-reboot" }
  }

  postgres_logging_parameters = {
    # Anything slower than a second is worth a line in the log; lowering this to
    # zero logs every statement and is a good way to fill a disk.
    "log_min_duration_statement" = { value = "1000", apply_method = "pending-reboot" }
    "log_connections"            = { value = "1", apply_method = "pending-reboot" }
    "log_disconnections"         = { value = "1", apply_method = "pending-reboot" }
    # Lock waits are the signal that turns "the database is slow" into a name.
    "log_lock_waits" = { value = "1", apply_method = "pending-reboot" }
    # DDL only. Logging every statement is a privacy problem as much as a volume
    # one, since bound values end up in the log.
    "log_statement" = { value = "ddl", apply_method = "pending-reboot" }
  }

  mysql_logging_parameters = {
    "slow_query_log"  = { value = "1", apply_method = "pending-reboot" }
    "long_query_time" = { value = "1", apply_method = "pending-reboot" }
    # FILE rather than TABLE: writing the slow log into a table puts the
    # diagnostic load onto the instance being diagnosed.
    "log_output" = { value = "FILE", apply_method = "pending-reboot" }
  }

  logging_parameters = !var.enable_logging_parameter_defaults ? {} : (
    local.is_postgres ? local.postgres_logging_parameters : local.mysql_logging_parameters
  )

  # Caller values win over module defaults, so an override is a one-line change
  # rather than a fork of the module.
  cluster_parameters = merge(local.tls_parameters, local.logging_parameters, var.cluster_parameters)

  # The instance group ships empty on purpose. It exists so per-member tuning has
  # somewhere to live, and so adding one parameter later does not mean attaching
  # a new group to every running instance.
  instance_parameters = var.instance_parameters
}

resource "aws_rds_cluster_parameter_group" "this" {
  name_prefix = "${var.name}-cluster-"
  description = "Cluster parameters for ${var.name}"
  family      = var.parameter_group_family

  dynamic "parameter" {
    for_each = local.cluster_parameters

    content {
      name         = parameter.key
      value        = parameter.value.value
      apply_method = parameter.value.apply_method
    }
  }

  tags = merge(local.tags, { Name = "${var.name}-cluster" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_db_parameter_group" "this" {
  name_prefix = "${var.name}-instance-"
  description = "Instance parameters for ${var.name}"
  family      = var.parameter_group_family

  dynamic "parameter" {
    for_each = local.instance_parameters

    content {
      name         = parameter.key
      value        = parameter.value.value
      apply_method = parameter.value.apply_method
    }
  }

  tags = merge(local.tags, { Name = "${var.name}-instance" })

  lifecycle {
    create_before_destroy = true
  }
}
