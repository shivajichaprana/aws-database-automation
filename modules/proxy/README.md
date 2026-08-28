# proxy

An RDS Proxy in front of an Aurora cluster: pooled connections, credentials that
rotate, and clients that authenticate with an IAM token instead of a password.

## What it creates

- An RDS Proxy registered against the cluster, refusing plaintext connections.
- A connection pool with a share of the cluster's connection limit, a warm idle
  set, and a borrow timeout so a client fails fast instead of queueing forever.
- One Secrets Manager secret per application user, **written without a password**
  — the module has nowhere to put one, the same as the cluster module.
- A rotation schedule per user, when a rotation function is named.
- A least-privilege role scoped to exactly the secrets declared, and nothing else.
- A security group for the proxy, egress scoped to the database port, plus the
  ingress rule on the cluster's own security group that the proxy needs and that
  is easy to forget.
- Optional read-only endpoints, so reporting traffic reaches readers without
  every caller having to know which host is which.
- A managed policy granting `rds-db:connect` through the proxy, attached to
  nothing.

## Why a proxy changes more than it looks like it does

Three things move when a proxy is introduced, and each has caught somebody out.

| What moves | Before | After |
|---|---|---|
| Who opens the database connection | The client | The proxy — so the cluster must admit the **proxy's** security group, not the client's |
| What an IAM policy names | The cluster's resource id | The **proxy's** resource id; a policy against the cluster grants a direct connection the client no longer makes |
| Where TLS is required | The cluster | Both ends, independently: client to proxy, and proxy to cluster |

The module handles the first two for you — it writes the cluster ingress rule
when you supply `database_security_group_id`, and it builds the connect policy
from the proxy's own resource id. The third is a setting on each side, so
`require_tls` here is separate from the parameter group on the cluster.

## Usage

```hcl
module "proxy" {
  source = "./modules/proxy"

  name               = "orders-proxy"
  engine             = "aurora-postgresql"
  cluster_identifier = module.aurora.cluster_identifier
  cluster_endpoint   = module.aurora.writer_endpoint
  database_name      = "orders"

  vpc_id                     = "vpc-0123456789abcdef0"
  subnet_ids                 = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  allowed_security_group_ids = ["sg-0123456789abcdef0"]
  database_security_group_id = module.aurora.security_group_id

  master_user_secret_arn = module.aurora.master_user_secret_arn
  secret_kms_key_arn     = module.aurora.kms_key_arn

  database_users = {
    app = {
      username            = "app_user"
      rotation_lambda_arn = "arn:aws:lambda:us-east-1:123456789012:function:rotate-aurora-credentials"
      rotation_days       = 30
    }
  }
}
```

A read-only endpoint, and a pool that leaves headroom for direct administrative
connections:

```hcl
module "proxy" {
  source = "./modules/proxy"

  name               = "orders-proxy"
  cluster_identifier = module.aurora.cluster_identifier
  cluster_endpoint   = module.aurora.writer_endpoint

  vpc_id                     = "vpc-0123456789abcdef0"
  subnet_ids                 = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  database_security_group_id = module.aurora.security_group_id

  master_user_secret_arn = module.aurora.master_user_secret_arn

  database_users = {
    app = {
      username   = "app_user"
      secret_arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:orders/app-AbCdEf"
    }
  }

  connection_pool = {
    max_connections_percent      = 80
    max_idle_connections_percent = 20
    connection_borrow_timeout    = 30
  }

  additional_endpoints = {
    reporting = { target_role = "READ_ONLY" }
  }
}
```

## Credentials

There is no password input, and no password is generated. A secret this module
creates holds the connection metadata a rotation function needs — engine, host,
port, username, database, and the master secret's ARN — and no password field.

That shape is chosen on purpose. The rotation strategy that can give a
passwordless secret its first password is the alternating-users one: it
authenticates as the master, recorded in `masterarn`, and sets the password for
the application user. A single-user rotation function cannot bootstrap such a
secret, because it logs in with the credential it is about to change.

Two consequences worth knowing before the first apply:

- **The database user has to exist.** This module manages AWS resources, not the
  contents of your database. Create the role and grant it what it needs, then let
  rotation set its password.
- **The target is not usable until rotation has run once.** Until then the proxy
  holds a credential with no password. That is a visible, diagnosable state, and
  it is a better one than a password sitting in a state file.

If you would rather manage the secret yourself, give the user a `secret_arn` and
the module will use it untouched.

## Connecting with an IAM token

Grant the `iam_auth_policy_arn` policy, or write the resource ARN yourself from
the `proxy_resource_id` output:

```
arn:aws:rds-db:<region>:123456789012:dbuser:<proxy_resource_id>/<username>
```

The proxy's resource id, not the cluster's. A client that reaches the database
through the proxy is never granted by a policy naming the cluster, and the
failure looks like an authentication problem rather than an authorization one.

Note that `iam_auth` and the secret are not alternatives: the client presents an
IAM token to the **proxy**, and the proxy presents the secret to the
**database**. Turning IAM authentication on does not remove the need for a
credential; it removes the need for the client to hold one.

## Connection pooling

| Setting | Default | Why you would change it |
|---|---|---|
| `max_connections_percent` | 100 | Leave headroom for direct connections — migrations, an administrator, a second proxy |
| `max_idle_connections_percent` | 50 | Lower on a bursty workload to release connections sooner; higher to avoid reconnect latency |
| `connection_borrow_timeout` | 120 | Lower it so a saturated pool fails fast and the caller retries, rather than piling up |
| `session_pinning_filters` | `[]` | MySQL only. Pinning defeats sharing, so exclude the cases you know are safe |
| `init_query` | unset | MySQL only. Session setup run on every new connection |

Session state pins a connection to one client, which is what stops it being
shared. Both MySQL-only settings are rejected at plan time on PostgreSQL rather
than accepted and ignored.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name` | string | — | Proxy name, 3-63 characters |
| `engine` | string | `aurora-postgresql` | Engine of the cluster behind the proxy |
| `cluster_identifier` | string | — | Cluster registered as the target |
| `cluster_endpoint` | string | `null` | Writer endpoint, recorded in created secrets |
| `database_name` | string | `null` | Default database recorded in created secrets |
| `database_port` | number | `null` | Port; null derives it from the engine |
| `vpc_id` | string | — | VPC the proxy is placed in |
| `subnet_ids` | list(string) | — | Private subnets, at least two |
| `allowed_security_group_ids` | list(string) | `[]` | Security groups permitted to reach the proxy |
| `allowed_cidr_blocks` | list(string) | `[]` | Address ranges permitted to reach the proxy |
| `database_security_group_id` | string | `null` | Cluster's security group, so the proxy can be admitted |
| `manage_database_ingress_rule` | bool | `true` | Add the proxy-to-cluster ingress rule |
| `database_egress_cidr_blocks` | list(string) | `[]` | Cluster's range, when its security group is managed elsewhere |
| `database_users` | map(object) | — | Users the proxy authenticates as |
| `require_tls` | bool | `true` | Refuse plaintext client connections |
| `idle_client_timeout_seconds` | number | `1800` | Idle client connection lifetime |
| `debug_logging` | bool | `false` | Write handled SQL to CloudWatch Logs |
| `connection_pool` | object | see above | Pool sizing and borrow timeout |
| `additional_endpoints` | map(object) | `{}` | Extra endpoints and their target role |
| `proxy_role_arn` | string | `null` | Existing role; null creates a scoped one |
| `master_user_secret_arn` | string | `null` | Master credential, recorded as `masterarn` |
| `secret_kms_key_arn` | string | `null` | Key encrypting created secrets |
| `additional_secret_kms_key_arns` | list(string) | `[]` | Keys guarding supplied secrets |
| `secret_recovery_window_days` | number | `30` | Days a deleted secret stays recoverable |
| `create_iam_auth_policy` | bool | `true` | Create the connect policy |
| `tags` | map(string) | `{}` | Tags applied to every resource |

### `database_users` entries

| Field | Type | Default | Description |
|---|---|---|---|
| `username` | string | — | Database role the proxy authenticates as |
| `secret_arn` | string | `null` | Existing secret; omit and one is created |
| `description` | string | `null` | Auth description shown on the proxy |
| `database_name` | string | `null` | Overrides the module-level database |
| `iam_auth` | bool | `true` | Require an IAM token from the client |
| `seeded_out_of_band` | bool | `false` | Acknowledge that something other than rotation sets the password |
| `rotation_lambda_arn` | string | `null` | Rotation function |
| `rotation_days` | number | `null` | Rotation interval; 30 when neither schedule form is set |
| `rotation_schedule_expression` | string | `null` | `rate(...)` or `cron(...)`, instead of an interval |
| `rotation_duration` | string | `null` | Rotation window, such as `2h` |

## Outputs

| Name | Description |
|---|---|
| `proxy_name` | Proxy name |
| `proxy_arn` | Proxy ARN |
| `proxy_endpoint` | Read/write endpoint clients connect to |
| `proxy_resource_id` | Resource id an `rds-db:connect` policy names |
| `additional_endpoints` | Extra endpoint hostnames, by name |
| `additional_endpoint_target_roles` | Whether each extra endpoint routes to readers or the writer |
| `security_group_id` | Security group in front of the proxy |
| `role_arn` | Role the proxy assumes |
| `secret_arns` | Secret backing each user |
| `managed_secret_arns` | Only the secrets created here |
| `rotation_enabled_users` | Users with a rotation schedule |
| `users_without_rotation` | Users whose credential nothing rotates |
| `iam_auth_resource_arns` | The connect resource ARN per user |
| `iam_auth_policy_arn` | Managed connect policy, or null |
| `port` | Port the proxy listens on |

## What is checked at plan time

- IAM authentication requires TLS, so the two settings cannot disagree.
- The proxy has a path to the cluster: a security group to reference, or a range.
- Idle connections cannot exceed the connections the pool is allowed to open.
- Session pinning filters and an init query are MySQL settings, and are refused
  on PostgreSQL rather than silently ignored.
- A created secret records `masterarn` and a host, so rotation has somewhere to
  connect and something to connect as.
- A user with neither an existing secret nor a rotation function has to say so.
