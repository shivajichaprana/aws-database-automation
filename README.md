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
| Observability | Performance Insights, log exports, and an alarm catalogue whose dimensions are derived rather than typed |
| Backups | An AWS Backup vault that outlives the cluster, optionally locked against deletion and copied to another region |
| One destination | Alarms, backup job events and drill reports arrive at a single topic, with the key and topic policies that publishing services actually need |

## Architecture at a glance

```mermaid
flowchart TB
    subgraph app["Application tier"]
        client["Client<br/>IAM auth or managed secret"]
    end

    subgraph data["Data tier — private subnets"]
        proxy["RDS Proxy<br/>shared pool, TLS both legs"]
        writer["Writer member"]
        readers["Reader members"]
        volume[("Cluster volume<br/>customer-managed key")]
    end

    subgraph evidence["Control and evidence"]
        drill["Failover drill<br/>weekly, armed by choice"]
        catalogue["Alarm catalogue<br/>dimensions derived from scope"]
        vault["Backup vault<br/>outlives the cluster"]
    end

    topic["One topic<br/>alarms, backup events, drill reports"]

    client --> proxy
    proxy --> writer
    proxy -.-> readers
    writer --- volume
    readers --- volume
    drill -->|"promote — only when armed"| writer
    writer --> catalogue
    readers --> catalogue
    volume --> vault
    drill --> topic
    catalogue --> topic
    vault --> topic
```

Compute and storage are separate: the cluster volume is replicated across three
Availability Zones and does not fail over, while the members in front of it do.
A promotion is a change of role, not a copy of data — which is what makes
rehearsing one on a schedule reasonable.

[`docs/architecture.md`](docs/architecture.md) walks through each component and
the decisions behind it.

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
  cluster holds something worth keeping — which is also why a backup vault is
  created by default and refuses to be destroyed while it holds anything.
- **An alarm with no defensible threshold is not shipped.** Too low and it pages
  until it is ignored; too high and it never fires while looking like coverage.
  The alarms that need a number from you are listed in an output instead of
  guessed at.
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
| `modules/monitoring/` | Alarm catalogue, dashboard, and the topic everything reports to |
| `modules/backup/` | AWS Backup vault, plan, retention lock and job alarms |
| `lambda/failover-tester/` | Function performing the individual drill steps |
| `tests/` | Offline suite for the drill function and its state machine |
| `docs/` | Architecture and the high-availability runbook |
| `Makefile` | Entry points for deploying, drilling and every validation gate |
| `.github/workflows/ci.yml` | Terraform validation, lint and the drill tests |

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
make init      # initialise the root and every module
make validate  # format, initialise and validate, exactly as the pipeline does
make plan
make deploy
```

`make help` lists every target.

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

## Alarms and the dashboard

The alarm set is a catalogue rather than a list of resources, and each entry
names a **scope** instead of its dimensions. An Aurora metric is published
against `DBInstanceIdentifier` or against `DBClusterIdentifier`, never both, and
an alarm carrying the wrong one sits in `INSUFFICIENT_DATA` for ever — which on a
dashboard is indistinguishable from an alarm that has never breached. Deriving
the dimensions from the scope is what stops the two drifting apart.

Six alarms ship enabled. Five wait for a number, because no correct threshold
exists for them without knowing the instance class or the workload:

```hcl
alarm_thresholds = {
  db-load-high     = 2   # the member's vCPU count
  connections-high = 800 # the ceiling for the chosen instance class
}

alert_email_addresses = ["database-oncall@example.invalid"]
```

Read `alarms_not_created` after the first apply. An entry there is coverage this
cluster does not have, which is worth knowing deliberately rather than during the
incident it would have caught. See
[`modules/monitoring`](modules/monitoring/README.md) for the full catalogue.

Everything the deployment says lands on one topic: the alarms, the backup job
events, and the drill's report. Both publish as service principals, so the topic
carries a customer-managed key and a topic policy admitting them — an omission in
either is accepted silently and delivers nothing.

## Backups that outlive the cluster

The cluster's own retention gives point-in-time restore for the cluster that
exists, and goes when it goes. A vault answers the other questions: the cluster
was deleted, the account was compromised, produce last March.

Both are on by default and they are not substitutes. The plan ships two rules —
a daily continuous-backup rule bounded at the service's 35-day point-in-time
window, and a monthly snapshot kept for a year.

```hcl
# A copy in another region, and a retention floor nobody can undercut.
backup_copy_destination_vault_arn = "arn:aws:backup:us-west-2:123456789012:backup-vault:orders-dr"

backup_vault_lock = {
  min_retention_days = 30
  max_retention_days = 400
  # changeable_for_days = 3   # compliance mode: irreversible after the grace period
}
```

Two things to know before applying it:

- **The vault will refuse to be destroyed** once it holds recovery points, and
  that refusal is the vault working. `backup_force_destroy` opts out of it.
- **A retention lock has to span every rule.** A window that excludes one is
  accepted by the service and then rejects every backup job afterwards, which
  arrives days later and looks like the schedule stopping. This configuration
  refuses to apply that combination.

See [`modules/backup`](modules/backup/README.md) for the lock modes, the window
semantics, and why cold storage is not offered.

## Modules

| Module | Purpose |
|---|---|
| [`modules/aurora`](modules/aurora/README.md) | Encrypted, private Aurora cluster with reviewed parameter groups |
| [`modules/proxy`](modules/proxy/README.md) | Pooled connections, rotating credentials and IAM authentication |
| [`modules/failover-testing`](modules/failover-testing/README.md) | Scheduled failover drills, measured and alarmed on |
| [`modules/monitoring`](modules/monitoring/README.md) | Alarms whose dimensions are derived, a dashboard, and one alert destination |
| [`modules/backup`](modules/backup/README.md) | Recovery points that outlive the cluster, locked and copied |

## Validation

Every gate runs locally with the same flags the pipeline uses, so a green run
here is a green run there.

```bash
make validate  # terraform fmt -check, then init -backend=false and validate per directory
make lint      # tflint across the root and every module
make test      # flake8, byte-compile, then the offline drill suite
make ci        # all three, in pipeline order
```

The drill suite runs fully offline: the AWS clients are replaced with in-memory
doubles and the state machine is analysed from its own template. It checks what
neither Terraform nor Step Functions does — that every path a state reads is
established on every route reaching it, and that every field the machine selects
out of a step is a field that step returns on every branch.

## Documentation

| Document | Contents |
|---|---|
| [`docs/architecture.md`](docs/architecture.md) | Component model, per-module walkthrough, design decisions |
| [`docs/ha-runbook.md`](docs/ha-runbook.md) | Rehearsing failover, responding to a real one, restoring data, routine checks |

## Prerequisites

- A VPC with at least two private subnets in different Availability Zones.
- Credentials with permission to manage RDS, KMS, Secrets Manager, IAM and
  CloudWatch in the target account.
- Clients that connect over TLS. The parameter groups reject plaintext
  connections, which is a behaviour change for a client migrated from a
  database that permitted them.

## License

MIT — see [LICENSE](LICENSE).
