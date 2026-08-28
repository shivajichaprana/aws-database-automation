# ---------------------------------------------------------------------------
# Credentials
#
# The repository's rule is that no password enters the configuration, and the
# proxy does not get an exception. A secret created here is written with the
# connection metadata a rotation function needs and NO password field, so there
# is never a credential in the plan, in state, or in whatever stores that state.
# Rotation is what puts the first password in: the alternating-users strategy
# authenticates as the master to set a password for the application user, which
# is the only rotation shape that can bootstrap a secret that has none.
#
# The consequence is worth stating plainly rather than discovering: until the
# secret holds a working password, the proxy has a credential it cannot use and
# the target will not report itself available.
# ---------------------------------------------------------------------------

locals {
  secret_engine = local.is_postgres ? "postgres" : "mysql"

  managed_secret_payloads = {
    for k, v in local.managed_secret_users : k => merge(
      {
        engine    = local.secret_engine
        host      = var.cluster_endpoint
        port      = local.port
        username  = v.username
        masterarn = var.master_user_secret_arn
      },
      # dbname is omitted rather than written as null when neither the user nor
      # the module names a database, so the rotation function sees a key that is
      # absent instead of one that is present and empty.
      v.database_name != null ? { dbname = v.database_name } : (
        var.database_name != null ? { dbname = var.database_name } : {}
      ),
    )
  }
}

resource "aws_secretsmanager_secret" "user" {
  for_each = local.managed_secret_users

  name_prefix             = "${var.name}/${each.key}-"
  description             = "Application credential for ${each.value.username} on ${var.cluster_identifier}"
  kms_key_id              = var.secret_kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_days

  tags = merge(local.tags, { Name = "${var.name}-${each.key}" })
}

resource "aws_secretsmanager_secret_version" "user" {
  for_each = local.managed_secret_users

  secret_id     = aws_secretsmanager_secret.user[each.key].id
  secret_string = jsonencode(local.managed_secret_payloads[each.key])

  lifecycle {
    # Rotation owns the value from here on. Without this, every plan after the
    # first rotation would propose replacing the live password with the
    # passwordless document written above.
    ignore_changes = [secret_string, version_stages]

    precondition {
      condition     = var.master_user_secret_arn != null
      error_message = "A secret created by this module records masterarn so rotation can set its first password. Supply master_user_secret_arn, or give the user an existing secret_arn."
    }

    precondition {
      condition     = var.cluster_endpoint != null
      error_message = "A secret created by this module records the host rotation connects to. Supply cluster_endpoint, or give the user an existing secret_arn."
    }
  }
}

resource "aws_secretsmanager_secret_rotation" "user" {
  for_each = local.rotation_users

  secret_id           = local.secret_arns[each.key]
  rotation_lambda_arn = each.value.rotation_lambda_arn

  # Exactly one of the two schedule forms is ever non-null: they conflict, and
  # the input validation rejects a user that sets both. Neither set falls back to
  # a 30-day interval rather than leaving a credential to age indefinitely.
  rotation_rules {
    automatically_after_days = each.value.rotation_schedule_expression != null ? null : (
      each.value.rotation_days != null ? each.value.rotation_days : 30
    )
    schedule_expression = each.value.rotation_schedule_expression
    duration            = each.value.rotation_duration
  }
}

# ---------------------------------------------------------------------------
# The role the proxy assumes
#
# Its whole job is reading the secrets declared above, so it is scoped to exactly
# those ARNs. A proxy role written as secretsmanager:GetSecretValue on "*" hands
# every secret in the account to anything that can reach the proxy.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "proxy_assume_role" {
  count = local.create_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["rds.amazonaws.com"]
    }

    # Scoped by account rather than by the proxy's ARN: the ARN contains a
    # generated resource id that does not exist until the proxy is created, and
    # the proxy cannot be created until this role exists.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "proxy" {
  count = local.create_role ? 1 : 0

  name_prefix        = "${substr(var.name, 0, 26)}-proxy-"
  description        = "Reads the database credentials presented by the ${var.name} proxy"
  assume_role_policy = data.aws_iam_policy_document.proxy_assume_role[0].json

  tags = merge(local.tags, { Name = "${var.name}-proxy" })
}

data "aws_iam_policy_document" "secrets" {
  count = local.create_role ? 1 : 0

  statement {
    sid       = "ReadTheDeclaredCredentials"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = values(local.secret_arns)
  }

  # Only for secrets on a customer managed key. A secret on the AWS-managed
  # Secrets Manager key needs no grant here, because that key already allows the
  # account to use it through Secrets Manager.
  dynamic "statement" {
    for_each = length(local.decrypt_key_arns) > 0 ? toset(["enabled"]) : toset([])

    content {
      sid       = "DecryptThoseCredentials"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = local.decrypt_key_arns

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["secretsmanager.${data.aws_region.current.name}.amazonaws.com"]
      }
    }
  }
}

resource "aws_iam_role_policy" "secrets" {
  count = local.create_role ? 1 : 0

  name_prefix = "secrets-"
  role        = aws_iam_role.proxy[0].id
  policy      = data.aws_iam_policy_document.secrets[0].json
}

# ---------------------------------------------------------------------------
# Connecting with an IAM token
#
# The resource in this policy is the PROXY's resource id, not the cluster's. A
# policy written against the cluster grants a direct connection and is silently
# useless for a client that now goes through the proxy, which is the single
# detail most often got wrong when a proxy is introduced.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "connect" {
  count = var.create_iam_auth_policy && length(local.iam_auth_users) > 0 ? 1 : 0

  statement {
    sid       = "ConnectThroughTheProxy"
    effect    = "Allow"
    actions   = ["rds-db:connect"]
    resources = values(local.iam_auth_resource_arns)
  }
}

resource "aws_iam_policy" "connect" {
  count = var.create_iam_auth_policy && length(local.iam_auth_users) > 0 ? 1 : 0

  name_prefix = "${substr(var.name, 0, 26)}-connect-"
  description = "Grants rds-db:connect through the ${var.name} proxy"
  policy      = data.aws_iam_policy_document.connect[0].json

  tags = merge(local.tags, { Name = "${var.name}-connect" })
}
