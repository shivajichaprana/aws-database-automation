# aws-database-automation

Terraform for running Amazon Aurora as a platform rather than as a one-off
database: encrypted clusters with reviewed parameter groups, pooled connections
through RDS Proxy, failover exercised on a schedule instead of assumed, and the
backup and monitoring configuration that makes an incident diagnosable.

## Capabilities

| Capability | What it provides |
|---|---|
| Cluster provisioning | Aurora PostgreSQL or MySQL clusters, customer-managed encryption at rest, TLS enforced in the parameter group, private subnets only |
| Credential handling | The master password is generated and owned by RDS in Secrets Manager. This configuration never accepts, prints, or stores one |
| Connection management | RDS Proxy in front of the cluster, with secret rotation and IAM authentication |
| Resilience | Failover exercised on a schedule, measured, and alarmed on — rather than assumed to work |
| Observability | Performance Insights, log exports, alarms and dashboards covering the signals that precede an outage |

## Design principles

- **No password ever enters the configuration.** Aurora can generate its own
  master password and keep it in Secrets Manager under a key you choose. Taking
  a password as an input would put it in the plan, in state, and in whatever
  stores that state — so the module has no input to pass one to.
- **Encrypted by default, with a key you own.** Storage encryption cannot be
  turned on after a cluster exists; it is a create-time decision, so the default
  is on and the key is customer-managed unless one is supplied.
- **Private by construction.** No public endpoint, no open ingress range, and
  clients are admitted by security group in preference to address range.
- **Enforce TLS where clients cannot opt out.** Requiring encrypted connections
  in the cluster parameter group applies to every client, including the ones
  written before the security review.
- **Deletion protection on, final snapshot taken.** The defaults assume the
  cluster holds something worth keeping.
- **Placeholders only.** Every account id, VPC id and ARN in this repository is
  an example. Nothing here is applied against a real account.

## Repository layout

| Path | Contents |
|---|---|
| `versions.tf` | Terraform and provider version constraints |
| `providers.tf` | Provider configuration and default tags |
| `variables.tf` | Input variables, validated at plan time |
| `main.tf` | Root configuration composing the modules |
| `outputs.tf` | Endpoints, identifiers and the managed secret ARN |
| `modules/aurora/` | Aurora cluster, parameter groups, encryption key and security group |
| `modules/proxy/` | RDS Proxy, connection pool, rotating credentials and the connect policy |
| `modules/failover-testing/` | Scheduled failover drill, its orchestration and its alarms |
| `lambda/failover-tester/` | Function performing the individual drill steps |

## Getting started

```hcl
module "database" {
  source = "github.com/<your-github-org>/aws-database-automation?ref=v1.0.0"

  name_prefix = "orders"
  vpc_id      = "vpc-0123456789abcdef0"
  subnet_ids  = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]

  allowed_security_group_ids = ["sg-0123456789abcdef0"]

  engine                 = "aurora-postgresql"
  engine_version         = "16"
  parameter_group_family = "aurora-postgresql16"

  instances = {
    writer  = { instance_class = "db.r6g.large", promotion_tier = 0 }
    reader1 = { instance_class = "db.r6g.large", promotion_tier = 1 }
  }
}
```

```bash
terraform init
terraform plan
terraform apply
```

## Connecting

No password is produced for you to copy. Grant `rds-db:connect` against the
`cluster_resource_id` output and connect with IAM credentials, or read the
RDS-managed secret named by `master_user_secret_arn` at runtime. Connections are
required to use TLS, which the cluster parameter group enforces rather than
leaving to each client.

## Pooled connections

A cluster has a connection limit, and an application that opens a connection per
request reaches it long before it reaches any limit that matters. RDS Proxy sits
in front and shares a pool between clients, which also means a failover is a
reconnect the proxy absorbs rather than an error every caller has to handle.

Set `enable_proxy` and declare the users the proxy holds credentials for:

```hcl
enable_proxy = true

database_users = {
  app = {
    username            = "app_user"
    rotation_lambda_arn = "arn:aws:lambda:us-east-1:123456789012:function:rotate-aurora-credentials"
    rotation_days       = 30
  }
}

proxy_additional_endpoints = {
  reporting = { target_role = "READ_ONLY" }
}
```

Three things change once a proxy is in the path, and the module handles the first
two: the cluster now has to admit the **proxy** rather than the client, an
`rds-db:connect` policy names the **proxy's** resource id rather than the
cluster's, and TLS has to be required at both ends because client-to-proxy and
proxy-to-cluster are separate connections. See
[`modules/proxy`](modules/proxy/README.md) for the detail.

## Exercising failover

Aurora fails over in seconds, in the same way that a backup restores in minutes:
both are true until the day they are needed. The drill turns the claim into a
weekly measurement.

It is created by default and armed by choice. Unarmed — the shipped default — it
snapshots the cluster, evaluates whether drilling would be safe, resolves which
member Aurora would promote and publishes a report, withholding only the
promotion itself. Applying this configuration therefore does not start failing
over a live database.

```hcl
# Rehearse first. Watch a report arrive, then arm it.
failover_drill_armed               = true
failover_drill_schedule_expression = "cron(0 3 ? * TUE *)"
failover_seconds_threshold         = 90

failover_drill_alert_emails = ["database-oncall@example.invalid"]
```

The permission follows the flag: an unarmed drill's role does not carry
`rds:FailoverDBCluster` at all, so whether a deployment can promote a reader is
answerable from IAM rather than from an environment variable.

Three things are worth knowing before arming it:

- **The drill can decline.** A cluster with one member, a cluster that is not
  `available`, or a cluster already missing a member is reported as `DECLINED`
  rather than drilled. Promoting in those states would cause an incident rather
  than rehearse one.
- **The number it reports is control-plane recovery** — promotion requested until
  the cluster is available behind a different, healthy writer. A client also
  waits for the writer endpoint to re-resolve and for its own pool to recover.
  RDS Proxy is what shortens that half.
- **It does not fail back.** After a drill the former writer is a reader, which
  is an equally valid state. A second promotion to restore symmetry would double
  the disruption, and promotion tiers decide the next real event regardless.

See [`modules/failover-testing`](modules/failover-testing/README.md) for the
outcome model, the alarm set, and the one alarm that is deliberately absent.

## Modules

| Module | Purpose |
|---|---|
| [`modules/aurora`](modules/aurora/README.md) | Encrypted, private Aurora cluster with reviewed parameter groups |
| [`modules/proxy`](modules/proxy/README.md) | Pooled connections, rotating credentials and IAM authentication |
| [`modules/failover-testing`](modules/failover-testing/README.md) | Scheduled failover drills, measured and alarmed on |

## Prerequisites

- A VPC with at least two private subnets in different Availability Zones.
- Credentials with permission to manage RDS, KMS, Secrets Manager, IAM and
  CloudWatch in the target account.
- Clients that connect over TLS. The parameter groups reject plaintext
  connections, which is a behaviour change for a client migrated from a
  database that permitted them.

## License

MIT — see [LICENSE](LICENSE).
