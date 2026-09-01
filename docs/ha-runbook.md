# High-availability runbook

Operating the platform: what runs without you, how to rehearse a failover, what
to do during a real one, and how to get data back.

Every identifier below is a placeholder. Substitute the values from
`terraform output`.

## Before you start

| Need | Command |
|---|---|
| The cluster's identifier | `terraform output -raw cluster_identifier` |
| Where writes go | `terraform output -raw writer_endpoint` |
| Where reads go | `terraform output -raw reader_endpoint` |
| Everything at once | `terraform output -json` |
| The dashboard | `terraform output -raw dashboard_url` |

An `aws` CLI configured for the account, and permission to read RDS, CloudWatch,
Step Functions and AWS Backup. Promoting a member or starting a restore needs
more than read access.

## The high-availability model

Aurora separates compute from storage. The cluster volume is replicated across
three Availability Zones and is not the thing that fails over; the **members**
in front of it are. One member is the writer, the rest are readers reading the
same volume, so a promotion is a change of role rather than a copy of data.

| Concept | What it means here |
|---|---|
| Writer endpoint | Always resolves to whichever member is currently the writer. Its hostname does not change during a failover; what it resolves to does. |
| Reader endpoint | Load-balances across the readers. A member being promoted leaves this set. |
| Promotion tier | Lower wins. A tier-0 member is chosen first when Aurora picks a new writer. |
| Members | Declared as a map, so removing one affects only that one. At least two are needed for a failover to have anywhere to go. |
| Subnets | At least two, in different Availability Zones — enforced at plan time. |

This is zonal resilience, not regional. Recovering from the loss of a region is
the vault's cross-region copy, not the failover path.

## What runs without you

| Cadence | What happens | Where it lands |
|---|---|---|
| Continuously | Cluster automated backups feed point-in-time restore for the retention window | The cluster |
| Daily | Continuous-backup rule keeps a vault-side point-in-time window bounded by the service at 35 days | The vault |
| Monthly | Snapshot rule takes a recovery point kept for a year | The vault |
| Weekly | Failover drill runs, measures, publishes a report | The topic |
| On breach | Alarms fire against the topic and any extra actions | The topic |

Read the actual configuration rather than trusting the table:

```bash
terraform output -json backup_rule_summary
terraform output -raw backup_point_in_time_window_days
terraform output -json failover_drill_alarm_names
```

## Rehearsing a failover

### Check the drill's state first

```bash
terraform output -raw failover_drill_armed
terraform output -raw failover_drill_poll_budget_seconds
```

`false` means the drill runs every step except the promotion. That is the
shipped default, and it is the right state to start from: it proves the
orchestration, the permissions and the reporting path without touching the
database.

### Run one on demand

```bash
make failover-test
```

The target starts an execution against the drill state machine and prints the
execution ARN. Watch it finish with:

```bash
make drill-status
```

Or directly:

```bash
aws stepfunctions describe-execution \
  --execution-arn arn:aws:states:us-east-1:123456789012:execution:orders-aurora-failover-drill:manual-01
```

### Read the outcome

The report names one of five outcomes:

| Outcome | Meaning | Alarm |
|---|---|---|
| `SUCCEEDED` | An armed drill promoted a reader and the cluster came back whole | none — plus `FailoverSeconds` published |
| `REHEARSED` | An unarmed drill ran every step and withheld the promotion | none |
| `DECLINED` | The cluster was not safe to drill, so nothing was promoted | `drill-declined` |
| `TIMED_OUT` | The promotion did not complete inside the poll budget | `drill-failed` |
| `FAILED` | A step failed, or the cluster did not come back whole | `drill-failed` |

A `DECLINED` result is not a failure of the drill — it is the drill refusing to
cause an incident. It *is* worth investigating, because a drill that keeps
declining is exercising nothing. The report carries the reason:

- the cluster is not `available` — it is already modifying, backing up or
  recovering;
- fewer members than `minimum_members` — there is nowhere to fail over to;
- no member is currently the writer;
- one or more members are not `available` — promoting would remove the
  redundancy the drill exists to prove.

### Arm it

Once a rehearsal has produced a report you are happy with:

```hcl
failover_drill_armed        = true
failover_seconds_threshold  = 90
failover_drill_alert_emails = ["database-oncall@example.invalid"]
```

```bash
make plan   # confirm rds:FailoverDBCluster appears on the drill role
make deploy
```

The threshold has to sit **below** the poll budget. A threshold above it can
never fire, because a failover that slow is reported as timed out instead — a
permanently silent alarm that looks like a passing signal. That combination is
refused at plan time.

Pick a schedule inside a window where a brief reconnect is acceptable. The
shipped default is 03:00 UTC on a Tuesday: not a weekend, not a release evening,
and far enough into the week that somebody is around to read the report.

## A real failover

### Confirming one happened

```bash
aws rds describe-db-clusters \
  --db-cluster-identifier orders-aurora \
  --query 'DBClusters[0].DBClusterMembers[?IsClusterWriter==`true`].DBInstanceIdentifier'

aws rds describe-events \
  --source-identifier orders-aurora \
  --source-type db-cluster \
  --duration 60
```

A failover appears in the event stream and the writer identifier changes. The
writer endpoint hostname does not.

### What clients experience

Existing connections to the old writer are dropped. A client reconnects and is
resolved to the new writer — provided it re-resolves DNS rather than caching the
address for the lifetime of the process. Two things shorten that gap:

- **RDS Proxy**, which holds the pool and absorbs the reconnect on the client's
  behalf. This is the difference between the control-plane number the drill
  measures and what a caller actually sees.
- **A client TTL that respects the record.** A JVM caching DNS indefinitely will
  keep trying the old address until it is restarted.

### If the cluster does not come back

1. **Check the cluster status**, not just the writer. `describe-db-clusters`
   reporting anything other than `available` means it is still working.
2. **Check every member.** A cluster can be available with a member still
   `rebooting` or `failed`; the drill's verification step calls that not whole.
3. **Look for a storage-level problem.** If no member can take the writer role,
   the issue is below the compute layer and a further promotion will not help.
4. **Escalate before promoting again by hand.** A second manual promotion during
   an unstable failover is how a recoverable event becomes a longer one.

### Promoting deliberately

Only when a specific member has to take over — an AZ being drained, for example:

```bash
aws rds failover-db-cluster \
  --db-cluster-identifier orders-aurora \
  --target-db-instance-identifier orders-aurora-reader1
```

Omit the target to let Aurora choose by promotion tier, which is what a real
event does. Do not repeat the call if it appears to hang: it is not idempotent,
and a second promotion can fail straight back.

## Triage: the cluster is slow

Work down the list. Each step has an alarm behind it when a threshold could be
stated.

1. **Is a member saturated?** `cpu-high` fires at sustained CPU above the
   default. Queries queue behind CPU well before it reaches 100 percent.
2. **Is a member out of memory?** `memory-low` uses an absolute floor rather
   than a fraction, because a small remainder is trouble on any instance class.
3. **Is local storage filling?** `local-storage-low` covers the scratch space
   sorts and temporary tables spill into. Exhausting it fails queries rather
   than the database, so it looks like an application fault.
4. **Are readers behind?** `replica-lag-high` means reads through the reader
   endpoint are returning correspondingly stale data.
5. **Are transactions deadlocking?** `deadlocks-high` sustained is a
   lock-ordering problem in the application, not a database fault.
6. **Is the connection count near the ceiling?** No default threshold exists —
   the limit follows the instance class. Supply one, or put the proxy in front.
7. **What is actually running?** Performance Insights answers this directly; the
   dashboard carries the load split between CPU and everything else.

Then check what you are *not* covered for:

```bash
terraform output -json alarms_not_created
```

Each entry is an alarm that produced nothing, with the reason. Supply the
missing threshold and re-apply:

```hcl
alarm_thresholds = {
  db-load-high     = 2   # the member's vCPU count
  connections-high = 800 # the ceiling for the chosen instance class
}
```

## Getting data back

Pick the source by the question being asked.

| Question | Source | Reaches back |
|---|---|---|
| "Undo the last few hours" | Cluster automated backups | `backup_retention_days` |
| "Restore to a point before the migration" | Vault continuous-backup rule | `backup_point_in_time_window_days` |
| "The cluster was deleted" | Vault recovery points | Rule retention |
| "Produce last March" | Vault monthly snapshots | Monthly rule retention |
| "The region is gone" | Copy in the destination vault | Copy retention |

### Point-in-time restore from the cluster

A restore always creates a **new** cluster. It never overwrites the existing one,
which is why it is safe to start while deciding.

```bash
aws rds restore-db-cluster-to-point-in-time \
  --source-db-cluster-identifier orders-aurora \
  --db-cluster-identifier orders-aurora-restored \
  --restore-to-time 2026-03-01T09:30:00Z \
  --db-subnet-group-name orders-aurora \
  --vpc-security-group-ids sg-0123456789abcdef0
```

The restored cluster has no members. Add one before it can serve anything, point
the application at it once verified, and remember it is outside Terraform state —
adopt it or delete it deliberately rather than leaving it running.

### Restore from the vault

```bash
aws backup list-recovery-points-by-backup-vault \
  --backup-vault-name orders-aurora-backup \
  --query 'RecoveryPoints[].{Arn:RecoveryPointArn,Created:CreationDate,Size:BackupSizeInBytes}'

aws backup start-restore-job \
  --recovery-point-arn arn:aws:rds:us-east-1:123456789012:cluster-snapshot:awsbackup:job-01 \
  --iam-role-arn "$(terraform output -raw backup_role_arn)" \
  --metadata file://restore-metadata.json
```

Check the lock before assuming a recovery point can be removed:

```bash
terraform output -json backup_vault_locked
```

In compliance mode, once the grace period has elapsed, no principal in the
account can shorten retention, delete a recovery point early, or delete the
vault. That is the point of it, and it is irreversible.

## Routine checks

| When | Check |
|---|---|
| Weekly | The drill report arrived, and the outcome was not `DECLINED` |
| Weekly | No backup job failure notification |
| Monthly | `alarms_not_created` is empty, or every entry is a deliberate choice |
| Monthly | A restore has been performed somewhere, into a scratch cluster |
| Quarterly | The failover threshold still matches what the application tolerates |
| On instance-class change | Connection and load thresholds still match the new class |

## Changing the configuration

| To change | Set | Takes effect |
|---|---|---|
| Which member is preferred as writer | `promotion_tier` on the member | Next failover |
| How long a slow failover is tolerated | `failover_seconds_threshold` | Next drill |
| When the drill runs | `failover_drill_schedule_expression` | Next schedule |
| Whether the drill promotes | `failover_drill_armed` | Next drill; the IAM grant follows |
| Alarm sensitivity | `alarm_thresholds`, `alarm_evaluation_periods` | On apply |
| Backup schedule or retention | `backup_rules` | Next job |
| Where a copy goes | `backup_copy_destination_vault_arn` | Next job |

Parameter changes default to `pending-reboot`, because the API rejects an
immediate apply for a static parameter while accepting a deferred apply for
either kind. A parameter change is not live until the member restarts.

## Tearing down

```bash
make destroy
```

Two things will stop it, and both are working as intended:

- **Deletion protection** on the cluster. Clear `deletion_protection` and apply
  before destroying.
- **The vault refusing to be deleted** while it holds recovery points.
  `backup_force_destroy` opts out, which deletes the recovery points with it.
  Consider whether the copy in the destination vault is the thing you actually
  want to keep.
