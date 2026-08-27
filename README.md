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
| Resilience | Failover exercised on a schedule and measured, rather than assumed to work |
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
| `modules/` | Reusable building blocks composed by the root configuration |

## Getting started

```hcl
module "database" {
  source = "github.com/<your-github-org>/aws-database-automation?ref=v1.0.0"

  name_prefix = "orders"
  vpc_id      = "vpc-0123456789abcdef0"
  subnet_ids  = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]

  allowed_security_group_ids = ["sg-0123456789abcdef0"]
}
```

```bash
terraform init
terraform plan
terraform apply
```

## Prerequisites

- A VPC with at least two private subnets in different Availability Zones.
- Credentials with permission to manage RDS, KMS, Secrets Manager, IAM and
  CloudWatch in the target account.
- Clients that connect over TLS. The parameter groups reject plaintext
  connections, which is a behaviour change for a client migrated from a
  database that permitted them.

## License

MIT — see [LICENSE](LICENSE).
