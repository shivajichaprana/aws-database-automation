# aurora

An Aurora cluster that is encrypted, private, and holds no credential you have
to look after.

## What it creates

- An Aurora PostgreSQL or MySQL cluster with storage encryption on, a customer
  managed key by default, and no public endpoint.
- A master password generated and owned by RDS in Secrets Manager. **There is no
  password input.** A password passed to Terraform lands in the plan, in state,
  and in whatever stores that state, so this module gives you nowhere to put one.
- A cluster parameter group enforcing TLS, plus query-logging defaults, and an
  instance parameter group as the place for per-member tuning.
- A DB subnet group across the private subnets you name.
- A security group open only on the database port, and only to the security
  groups or address ranges you name. No egress rule unless you ask for one.
- An Enhanced Monitoring role, when monitoring is enabled.
- Cluster members keyed by name, each with Performance Insights on by default.

## Usage

```hcl
module "aurora" {
  source = "./modules/aurora"

  name                   = "orders"
  engine                 = "aurora-postgresql"
  engine_version         = "16"
  parameter_group_family = "aurora-postgresql16"
  database_name          = "orders"

  vpc_id                     = "vpc-0123456789abcdef0"
  subnet_ids                 = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  allowed_security_group_ids = ["sg-0123456789abcdef0"]

  instances = {
    writer  = { instance_class = "db.r6g.large", promotion_tier = 0 }
    reader1 = { instance_class = "db.r6g.large", promotion_tier = 1 }
  }

  backup_retention_days = 21
  tags                  = { Owner = "platform" }
}
```

Serverless v2, with the capacity range and the class declared together:

```hcl
module "aurora" {
  source = "./modules/aurora"

  name       = "reporting"
  vpc_id     = "vpc-0123456789abcdef0"
  subnet_ids = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]

  instances = {
    writer = { instance_class = "db.serverless", promotion_tier = 0 }
    reader = { instance_class = "db.serverless", promotion_tier = 1 }
  }

  serverless_v2 = {
    min_capacity = 0.5
    max_capacity = 16
  }
}
```

A mixed cluster — a provisioned writer with serverless readers — is supported:
declare `serverless_v2` and give only the readers the `db.serverless` class.

## Connecting

The module never exposes a password. Two ways to connect:

- **IAM authentication**, on by default. Grant `rds-db:connect` on
  `arn:aws:rds-db:<region>:123456789012:dbuser:<cluster_resource_id>/<db_user>`,
  using the `cluster_resource_id` output rather than the cluster name, so the
  policy survives a rename.
- **The managed secret.** Read `master_user_secret_arn` and fetch the value at
  runtime from Secrets Manager. Reserve this for administrative use; application
  traffic is better served by IAM authentication or a dedicated role.

TLS is enforced in the parameter group, so a client that connects without it is
refused. That is a behaviour change for anything migrated from a database that
permitted plaintext, and it is worth checking before the cutover rather than
during it.

## Behaviour worth knowing

| Decision | Why it is this way |
|---|---|
| No password input | A credential in the configuration is a credential in state |
| `storage_encrypted` always true | Encryption is a create-time property; it cannot be added to a live cluster |
| Parameter defaults at cluster level | A member added later inherits them instead of starting unconfigured |
| `apply_method` defaults to `pending-reboot` | An immediate apply is rejected for a static parameter; a deferred apply is accepted for either kind |
| Parameter groups use `name_prefix` | Changing the family replaces the group, and a group attached to a running cluster cannot be deleted |
| Security group uses `name_prefix` | Same reason: an attached security group cannot be deleted before its replacement exists |
| No egress rule by default | A database answers connections, it does not open them |
| `deletion_protection` on, final snapshot taken | The default assumes the cluster holds something worth keeping |
| Instances declared as a map | The key ties a member to its state entry, so removing one does not renumber the rest |
| `enabled_cloudwatch_logs_exports` checked against the engine | An export the engine does not publish is otherwise accepted and silently ignored |

The final snapshot is named `<name>-final`. Deleting and recreating the same
cluster twice will collide with the earlier snapshot, so rename or remove it
first.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name` | string | — | Cluster identifier, 3-40 characters |
| `engine` | string | `aurora-postgresql` | `aurora-postgresql` or `aurora-mysql` |
| `engine_version` | string | `16` | Major-only is allowed and avoids minor-version churn |
| `parameter_group_family` | string | `aurora-postgresql16` | Must belong to the chosen engine |
| `database_name` | string | `null` | Initial database, or none |
| `master_username` | string | `dbadmin` | Master user name; there is no password input |
| `port` | number | `null` | Null selects 5432 or 3306 by engine |
| `vpc_id` | string | — | VPC for the security group |
| `subnet_ids` | list(string) | — | At least two, in different Availability Zones |
| `allowed_security_group_ids` | list(string) | `[]` | Clients admitted by security group |
| `allowed_cidr_blocks` | list(string) | `[]` | Clients admitted by range; `0.0.0.0/0` is rejected |
| `allow_egress` | bool | `false` | Whether the cluster may open outbound connections |
| `instances` | map(object) | writer + reader | Members, keyed by a stable short name |
| `serverless_v2` | object | `null` | Capacity range, required with `db.serverless` |
| `create_kms_key` | bool | `true` | Create a customer managed key |
| `kms_key_arn` | string | `null` | Use an existing key instead |
| `kms_deletion_window_days` | number | `30` | Waiting period before key deletion |
| `performance_insights_kms_key_arn` | string | `null` | Separate key for Performance Insights |
| `backup_retention_days` | number | `14` | 1 to 35 |
| `preferred_backup_window` | string | `03:00-04:00` | UTC |
| `preferred_maintenance_window` | string | `sun:05:00-sun:06:00` | UTC |
| `backtrack_window_seconds` | number | `0` | Aurora MySQL only |
| `deletion_protection` | bool | `true` | Refuse deletion through the API |
| `skip_final_snapshot` | bool | `false` | Delete without a final snapshot |
| `apply_immediately` | bool | `false` | Apply changes outside the maintenance window |
| `auto_minor_version_upgrade` | bool | `true` | Allow minor upgrades in the window |
| `allow_major_version_upgrade` | bool | `false` | Permit a major engine upgrade |
| `copy_tags_to_snapshot` | bool | `true` | Keep snapshots attributable |
| `storage_type` | string | `null` | `aurora` or `aurora-iopt1` |
| `iam_database_authentication_enabled` | bool | `true` | Connect with IAM credentials |
| `enabled_cloudwatch_logs_exports` | list(string) | `null` | Null selects the engine's default set |
| `monitoring_interval` | number | `60` | Enhanced Monitoring seconds; zero disables |
| `monitoring_role_arn` | string | `null` | Bring your own monitoring role |
| `performance_insights_enabled` | bool | `true` | Collect Performance Insights |
| `performance_insights_retention_days` | number | `7` | 7, 731, or a multiple of 31 |
| `cluster_parameters` | map(object) | `{}` | Overrides merged over the defaults |
| `instance_parameters` | map(object) | `{}` | Per-member parameter overrides |
| `enable_logging_parameter_defaults` | bool | `true` | Escape hatch for a family that rejects one |
| `tags` | map(string) | `{}` | Tags for the resources created here |

## Outputs

| Name | Description |
|---|---|
| `cluster_identifier` | Cluster identifier |
| `cluster_arn` | Cluster ARN |
| `cluster_resource_id` | Immutable id used in `rds-db:connect` policies |
| `writer_endpoint` | Always resolves to the current writer |
| `reader_endpoint` | Load-balances across the readers |
| `port` | Port the cluster listens on |
| `engine_version_actual` | Version actually running |
| `database_name` | Initial database, or null |
| `master_user_secret_arn` | ARN of the RDS-managed credential secret |
| `security_group_id` | Security group guarding the database port |
| `subnet_group_name` | DB subnet group name |
| `kms_key_arn` | Key in use, or null for the AWS-managed key |
| `cluster_parameter_group_name` | Group carrying the enforced settings |
| `instance_parameter_group_name` | Group attached to every member |
| `monitoring_role_arn` | Enhanced Monitoring role, or null |
| `instance_identifiers` | Member identifiers by key |
| `instance_endpoints` | Member endpoints by key |
