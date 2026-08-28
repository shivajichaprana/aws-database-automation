data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  is_postgres = var.engine == "aurora-postgresql"

  # RDS Proxy is configured by engine family rather than by engine, and the port
  # follows the engine, so both are derived instead of asked for.
  engine_family = local.is_postgres ? "POSTGRESQL" : "MYSQL"
  default_port  = local.is_postgres ? 5432 : 3306
  port          = var.database_port != null ? var.database_port : local.default_port

  # A user that names no secret gets one created here. Those two sets are tracked
  # separately all the way through, because a created secret is born without a
  # password and a supplied one is assumed to be complete.
  managed_secret_users  = { for k, v in var.database_users : k => v if v.secret_arn == null }
  supplied_secret_users = { for k, v in var.database_users : k => v if v.secret_arn != null }

  secret_arns = merge(
    { for k, v in local.supplied_secret_users : k => v.secret_arn },
    { for k, v in local.managed_secret_users : k => aws_secretsmanager_secret.user[k].arn },
  )

  rotation_users = { for k, v in var.database_users : k => v if v.rotation_lambda_arn != null }

  # Users the proxy will require an IAM token from. This is about how a CLIENT
  # proves itself to the proxy; the proxy still presents the secret to the
  # database either way, which is the distinction the two settings blur.
  iam_auth_users = { for k, v in var.database_users : k => v if v.iam_auth }

  # A created secret has no password until rotation writes one, so a user with
  # neither a supplied secret nor a rotation function is holding a credential
  # somebody has to remember to seed. Surfaced as an output rather than hidden.
  users_without_rotation = sort([
    for k, v in var.database_users : k if v.rotation_lambda_arn == null
  ])

  create_role = var.proxy_role_arn == null
  role_arn    = var.proxy_role_arn != null ? var.proxy_role_arn : aws_iam_role.proxy[0].arn

  decrypt_key_arns = distinct(compact(concat(
    [var.secret_kms_key_arn],
    var.additional_secret_kms_key_arns,
  )))

  # The proxy ARN ends in its resource id — arn:...:db-proxy:prx-0123456789abcdef
  # — and that id, not the cluster's, is what an IAM policy names when granting
  # a connection THROUGH the proxy. Deriving it from the ARN keeps this working
  # across provider versions that expose the id under different attributes.
  proxy_resource_id = element(split(":", aws_db_proxy.this.arn), 6)

  iam_auth_resource_arns = {
    for k, v in local.iam_auth_users :
    k => "arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:dbuser:${local.proxy_resource_id}/${v.username}"
  }

  manage_database_ingress = var.database_security_group_id != null && var.manage_database_ingress_rule

  tags = merge(var.tags, { Engine = var.engine })
}

# ---------------------------------------------------------------------------
# Reachability
#
# The proxy changes who talks to whom. Clients stop connecting to the cluster and
# connect here instead, and the proxy becomes the only thing that opens a
# database connection — so it needs egress the cluster's own security group never
# needed, and the cluster needs to admit the proxy rather than the client.
# ---------------------------------------------------------------------------

resource "aws_security_group" "this" {
  name_prefix = "${var.name}-proxy-"
  description = "Client access to the ${var.name} database proxy"
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${var.name}-proxy" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "from_security_groups" {
  for_each = toset(var.allowed_security_group_ids)

  security_group_id            = aws_security_group.this.id
  description                  = "Proxy access from ${each.value}"
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = local.port
  to_port                      = local.port

  tags = local.tags
}

resource "aws_vpc_security_group_ingress_rule" "from_cidr_blocks" {
  for_each = toset(var.allowed_cidr_blocks)

  security_group_id = aws_security_group.this.id
  description       = "Proxy access from ${each.value}"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = local.port
  to_port           = local.port

  tags = local.tags
}

# Egress is scoped to the database port, and by preference to the cluster's own
# security group. A blanket outbound rule would let the proxy's interfaces reach
# anything in the VPC, which is a poor trade for a component that only ever needs
# to talk to one cluster.
resource "aws_vpc_security_group_egress_rule" "to_database" {
  count = var.database_security_group_id != null ? 1 : 0

  security_group_id            = aws_security_group.this.id
  description                  = "Connections to the cluster behind ${var.name}"
  referenced_security_group_id = var.database_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = local.port
  to_port                      = local.port

  tags = local.tags
}

resource "aws_vpc_security_group_egress_rule" "to_database_cidr_blocks" {
  for_each = toset(var.database_egress_cidr_blocks)

  security_group_id = aws_security_group.this.id
  description       = "Connections to the cluster at ${each.value}"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = local.port
  to_port           = local.port

  tags = local.tags
}

# The rule that is easy to miss: the cluster has to admit the proxy. A client's
# existing rule admits the client, which no longer opens the connection.
resource "aws_vpc_security_group_ingress_rule" "database_from_proxy" {
  count = local.manage_database_ingress ? 1 : 0

  security_group_id            = var.database_security_group_id
  description                  = "Database access from the ${var.name} proxy"
  referenced_security_group_id = aws_security_group.this.id
  ip_protocol                  = "tcp"
  from_port                    = local.port
  to_port                      = local.port

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Proxy
# ---------------------------------------------------------------------------

resource "aws_db_proxy" "this" {
  name          = var.name
  engine_family = local.engine_family
  role_arn      = local.role_arn

  vpc_subnet_ids         = var.subnet_ids
  vpc_security_group_ids = [aws_security_group.this.id]

  require_tls         = var.require_tls
  idle_client_timeout = var.idle_client_timeout_seconds
  debug_logging       = var.debug_logging

  dynamic "auth" {
    for_each = var.database_users

    content {
      auth_scheme = "SECRETS"
      description = auth.value.description != null ? auth.value.description : "Connections as ${auth.value.username}"
      iam_auth    = auth.value.iam_auth ? "REQUIRED" : "DISABLED"
      secret_arn  = local.secret_arns[auth.key]
      username    = auth.value.username
    }
  }

  tags = merge(local.tags, { Name = var.name })

  # The role's permission to read the secrets has to exist before the proxy is
  # validated against them, and nothing else in the configuration expresses that
  # ordering.
  depends_on = [aws_iam_role_policy.secrets]

  lifecycle {
    precondition {
      condition     = var.require_tls || length(local.iam_auth_users) == 0
      error_message = "IAM authentication requires require_tls: the token is a signed credential and must not cross a plaintext connection. Set require_tls, or set iam_auth to false on every user."
    }

    precondition {
      condition     = var.database_security_group_id != null || length(var.database_egress_cidr_blocks) > 0
      error_message = "The proxy needs a path to the cluster. Supply database_security_group_id, or name the cluster's range in database_egress_cidr_blocks."
    }
  }
}

# ---------------------------------------------------------------------------
# Connection pool and target
# ---------------------------------------------------------------------------

resource "aws_db_proxy_default_target_group" "this" {
  db_proxy_name = aws_db_proxy.this.name

  connection_pool_config {
    connection_borrow_timeout    = var.connection_pool.connection_borrow_timeout
    init_query                   = var.connection_pool.init_query
    max_connections_percent      = var.connection_pool.max_connections_percent
    max_idle_connections_percent = var.connection_pool.max_idle_connections_percent
    session_pinning_filters      = var.connection_pool.session_pinning_filters
  }

  lifecycle {
    precondition {
      condition     = length(var.connection_pool.session_pinning_filters) == 0 || !local.is_postgres
      error_message = "connection_pool.session_pinning_filters applies to MySQL only. On PostgreSQL, avoid pinning by not holding session state across statements."
    }

    precondition {
      condition     = var.connection_pool.init_query == null || !local.is_postgres
      error_message = "connection_pool.init_query applies to MySQL only. On PostgreSQL, set session state in the application after connecting."
    }
  }
}

resource "aws_db_proxy_target" "cluster" {
  db_proxy_name         = aws_db_proxy.this.name
  target_group_name     = aws_db_proxy_default_target_group.this.name
  db_cluster_identifier = var.cluster_identifier
}

# An additional endpoint is a second hostname on the same proxy. The read-only
# form routes to readers, so a cluster with no reader has nowhere for that
# traffic to go — a condition the cluster owns and this module cannot see.
resource "aws_db_proxy_endpoint" "additional" {
  for_each = var.additional_endpoints

  db_proxy_name          = aws_db_proxy.this.name
  db_proxy_endpoint_name = each.key
  vpc_subnet_ids         = var.subnet_ids
  vpc_security_group_ids = [aws_security_group.this.id]
  target_role            = each.value.target_role

  tags = merge(local.tags, { Name = "${var.name}-${each.key}" })
}
