# Architecture

## Why a platform rather than a database

A single Aurora cluster is a handful of console clicks. What takes the time is
everything around it: the key that encrypts it, the parameter group that stops a
client connecting in plaintext, the proxy that keeps a connection storm off it,
the evidence that failover actually works, and the recovery points that survive
the cluster being deleted. Each of those is easy to leave for later and hard to
add afterwards — storage encryption cannot be turned on after creation, a
retention lock cannot cover recovery points that were never taken, and a
failover drill run for the first time during an incident is not a drill.

This configuration composes those decisions into one deployment, and makes the
ones that cannot be made for you visible instead of guessing at them.

## Component model

```mermaid
flowchart TB
    subgraph app["Application tier"]
        client["Client<br/>IAM auth or managed secret"]
    end

    subgraph data["Data tier — private subnets, no public endpoint"]
        proxy["RDS Proxy<br/>shared pool, TLS on both legs"]
        writer["Writer member<br/>promotion tier 0"]
        readers["Reader members<br/>promotion tier 1 and above"]
        volume[("Cluster volume<br/>customer-managed key")]
        secret["Secrets Manager<br/>RDS-owned master credential"]
    end

    subgraph evidence["Control and evidence"]
        drill["Failover drill<br/>state machine, weekly"]
        catalogue["Alarm catalogue<br/>dimensions derived from scope"]
        board["Dashboard"]
        vault["Backup vault<br/>outlives the cluster"]
    end

    topic["One topic<br/>alarms, backup job events, drill reports"]

    client --> proxy
    proxy --> writer
    proxy -.-> readers
    writer --- volume
    readers --- volume
    writer --- secret
    proxy --- secret
    drill -->|"promote — only when armed"| writer
    writer --> catalogue
    readers --> catalogue
    catalogue --> board
    volume --> vault
    drill --> topic
    catalogue --> topic
    vault --> topic
```

Five modules, composed by the root configuration:

| Module | Owns | Created |
|---|---|---|
| `modules/aurora` | Cluster, members, parameter groups, encryption key, security group | Always |
| `modules/proxy` | RDS Proxy, connection pool, per-user secrets, connect policy | `enable_proxy` — off by default |
| `modules/failover-testing` | Drill function, state machine, schedule, drill alarms | `enable_failover_drills` — on, unarmed |
| `modules/monitoring` | Alarm catalogue, dashboard, alert topic and its key | `enable_monitoring` — on |
| `modules/backup` | Vault, key, plan, selection, role, job alarms | `enable_backup_plan` — on |

## The cluster

**No password input exists.** `manage_master_user_password` has RDS generate the
master credential and keep it in a Secrets Manager secret encrypted with the
cluster's key. A password accepted as a variable would appear in the plan, in
state, and in whatever stores that state, so the module offers no way to pass
one. Only the secret ARN is surfaced.

**Encryption is a create-time decision.** Storage encryption cannot be enabled on
a cluster that already exists, so it is unconditionally on and the key is
customer-managed unless one is supplied. The same key covers storage, the master
secret and Performance Insights, and carries a separate `kms:CreateGrant`
statement because encrypted volumes and snapshots outlive any single API call.

**TLS is enforced where clients cannot opt out of it.** The cluster parameter
group sets `rds.force_ssl` on PostgreSQL and `require_secure_transport` on
MySQL. Leaving encryption to each client means the oldest client decides.

**Members are a map, not a list.** Removing one member from a list renumbers
every member after it, which Terraform reads as replacing them. Keying members by
a stable short name means removing a reader affects only that reader.

**Parameter groups are replaced, not edited in place.** Both groups and the
security group use `name_prefix` with `create_before_destroy`, because a group
attached to a running cluster cannot be deleted until its replacement has been
adopted.

One trap worth recording: `db_instance_parameter_group_name` on the cluster
resource is only meaningful alongside a major-version upgrade. The instance
parameter group is attached to each member instead.

## The proxy

A cluster has a connection ceiling derived from its instance class, and an
application that opens a connection per request reaches it long before it
reaches any limit that matters. The proxy shares one pool between clients, and
absorbs a failover as a reconnect rather than as an error every caller has to
handle.

Three things move when a proxy enters the path, and two of them fail silently if
missed:

1. **The proxy now opens the database connection.** The cluster's security group
   has to admit the proxy, not the client. The module writes that rule; a
   client's existing rule now admits something that no longer connects.
2. **An `rds-db:connect` policy has to name the proxy's resource id**, not the
   cluster's. A policy naming the cluster grants a direct connection the client
   no longer makes.
3. **TLS is required at both ends independently.** Client-to-proxy and
   proxy-to-cluster are separate connections with separate settings.

Credentials keep the same rule as the cluster: a secret created here is written
with connection metadata and no password field. The only rotation strategy that
can bootstrap a passwordless secret is the alternating-users one, which
authenticates as the master to set the application user's password — a
single-user function cannot, because it logs in with the credential it is about
to change. The value is then owned by rotation, not by Terraform.

`enable_proxy` is off by default because a proxy needs at least one application
user to hold a credential for, and this configuration will not invent one.

## The failover drill

Aurora fails over in seconds in the same way a backup restores in minutes: both
are true until the day they are needed. The drill turns the claim into a
measurement on a schedule.

```mermaid
sequenceDiagram
    participant S as Schedule
    participant M as State machine
    participant F as Drill function
    participant C as Cluster
    participant T as Topic

    S->>M: start execution
    M->>F: describe
    F->>C: describe cluster and members
    F-->>M: snapshot, safe or declined
    alt not safe to drill
        M->>F: report (DECLINED)
        F->>T: publish, emit metrics
    else safe
        M->>F: failover
        F->>C: promote — only when armed
        loop until complete or budget spent
            M->>F: poll
            F->>C: describe cluster
        end
        M->>F: verify
        F->>C: describe members
        M->>F: report
        F->>T: publish, emit metrics
    end
```

The function performs **one step per invocation** rather than running the whole
drill in a single call, so each step is separately retried, separately timed and
separately visible in the execution history when it goes wrong.

Decisions worth knowing:

- **Created by default, armed by choice.** Unarmed, the drill runs every step
  and withholds only the promotion. The IAM statement granting
  `rds:FailoverDBCluster` is gated on the same flag, so whether a deployment can
  promote a reader is answerable from IAM rather than from an environment
  variable.
- **The drill can decline.** Fewer than `minimum_members` members, a cluster
  that is not `available`, no current writer, or any member not `available` all
  produce `DECLINED`. Promoting on a single-member cluster is a reboot — an
  outage with no failover in it.
- **The promotion carries no retry.** `FailoverDBCluster` is not idempotent, and
  a retried transport error would promote twice; on a two-member cluster that
  means failing straight back. Every other step retries only the transient
  function-service errors.
- **Completion is three conditions.** The cluster is `available`, a *different*
  member is writing, and that member is itself healthy. A cluster is briefly
  still available at the start of a failover, behind the outgoing writer.
- **Verification asks whether it came back whole** — former writer rejoined and
  healthy, no member lost, reader endpoint published — and reports a list of
  named issues rather than one bit.
- **It does not fail back.** After a drill the former writer is a reader, which
  is an equally valid state; a second promotion for symmetry would double the
  disruption, and promotion tiers decide the next real event regardless.

### What the number means

`FailoverSeconds` measures **control-plane recovery**: promotion requested until
the cluster is available behind a different, healthy writer. A client also waits
for the writer endpoint to re-resolve and for its own pool to recover, which
this cannot observe from outside the VPC. The gap is documented rather than
folded into the figure, and RDS Proxy is what shortens that half.

### The alarm that is deliberately absent

There is no "the drill has stopped running" alarm. A CloudWatch alarm cannot
distinguish a schedule that stopped firing from one that has not fired yet, and
its evaluation period is capped at a day while the drill runs weekly. The
schedule rule is managed by this configuration, so a rule disabled by hand
surfaces as drift on the next plan. That is the detection route, and it is a
choice rather than an omission.

## Alarms

The alarm set is a **catalogue** and each entry names a *scope* rather than its
dimensions. An Aurora metric is published against `DBInstanceIdentifier` or
against `DBClusterIdentifier`, never both, and an alarm carrying the wrong one
sits in `INSUFFICIENT_DATA` for ever — which on a dashboard is indistinguishable
from an alarm that has never breached. Deriving the dimensions from the scope is
what stops the two drifting apart. For the same reason no entry sets a `unit`: a
unit that does not match the published one produces an alarm that never
evaluates.

An alarm ships enabled only when a threshold can be stated without knowing the
instance class or the workload. The rest are named in `alarms_not_created` with
the reason, because absent coverage is worth knowing deliberately rather than
during the incident it would have caught. Entries whose prerequisite is missing —
Performance Insights off, no serverless member — are dropped rather than created
against a metric that can never produce a datapoint.

Every alarm treats missing data as not breaching and carries no OK action: these
fire on something happening and return to OK when the datapoint ages out, not
because anything was fixed.

## Backups

The cluster's own retention and the vault answer different questions, which is
why both are on and neither replaces the other.

| | Cluster automated backups | Backup vault |
|---|---|---|
| Answers | "Undo the last few hours" | "The cluster was deleted"; "produce last March" |
| Survives cluster deletion | No | Yes |
| Can be locked against deletion | No | Yes |
| Can be copied to another region | No | Yes |

The plan ships two rules doing different jobs: a daily rule enabling continuous
backup, which is what point-in-time restore is made of and is bounded by the
service at 35 days, and a monthly snapshot for a horizon that outlives an
operational mistake.

Both backup windows measure from the **scheduled** time rather than from the
moment a job starts, which is why the completion window has to exceed the start
window.

Cold storage is deliberately not offered. Its tiering rules do not apply
uniformly across resource types, and a transition that never happens is accepted
at plan time and quietly does nothing.

A retention lock has to span every rule. A window excluding one is accepted by
the service and then rejects every backup job afterwards — arriving days later,
looking like the schedule stopping. That combination is refused at plan time.

## One destination

Alarms, backup job events and drill reports all arrive at a single topic, so an
operator subscribes once rather than per concern.

The topic carries a customer-managed key because CloudWatch and AWS Backup both
publish as **service principals**, and the AWS-managed SNS key's policy cannot be
edited to admit them. A topic encrypted with that key would accept the
configuration and then deliver nothing. One publisher list drives the topic
policy and the key policy together, because a service needs both grants and
having only one fails the same silent way.

The vault name is derived once in the root configuration rather than read back
from the backup module: the dashboard graphs the vault's job counts while the
vault publishes its events to the monitoring module's topic, so reading each
output from the other would be a cycle.

## Design decisions

1. **No password input.** The absence of the variable is the control. Anything
   weaker relies on remembering not to use it.
2. **Encrypt at create time with a key you own.** Not retrofittable, so not
   optional.
3. **Enforce TLS in the parameter group.** Client-side enforcement means the
   least careful client sets the policy.
4. **Members are a keyed map.** Removing one must not renumber the others.
5. **Created by default, armed by choice.** Applying a configuration should not
   begin failing over a live database, and the IAM grant follows the flag so the
   armed state is visible where permissions are audited.
6. **A drill that would cause an incident declines instead.** Refusing to run is
   a result; it is reported and alarmed on rather than hidden.
7. **Never retry a non-idempotent promotion.** A retried transport error is a
   second failover.
8. **Report control-plane recovery honestly.** State the gap to client-visible
   recovery rather than quietly widening the definition.
9. **Derive alarm dimensions from a declared scope.** A wrong dimension is
   invisible in exactly the situation the alarm exists for.
10. **Withhold an alarm with no defensible threshold, and say so in an output.**
    Too low pages until ignored; too high looks like coverage and never fires.
11. **Give the cluster a vault that outlives it.** Automated backups die with
    the resource they protect.
12. **One topic, with the key and topic policies its publishers actually need.**
    Both omissions fail silently.
13. **Placeholders only.** Nothing here is applied against a real account.

## Further reading

| Document | Contents |
|---|---|
| [`docs/ha-runbook.md`](ha-runbook.md) | Operating the platform: drills, failover, restore, triage |
| [`modules/aurora`](../modules/aurora/README.md) | Cluster inputs, parameter defaults, preconditions |
| [`modules/proxy`](../modules/proxy/README.md) | Pool settings, credential model, connect policy |
| [`modules/failover-testing`](../modules/failover-testing/README.md) | Outcome model, alarm set, safety checks |
| [`modules/monitoring`](../modules/monitoring/README.md) | Full alarm catalogue and dashboard layout |
| [`modules/backup`](../modules/backup/README.md) | Lock modes, window semantics, copy behaviour |
