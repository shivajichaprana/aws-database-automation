# failover-tester

Performs the steps of a scheduled Aurora failover drill. A state machine invokes
this function once per step; it does not run a drill end to end in a single
call.

## Actions

| Action | What it does | Mutating |
|---|---|---|
| `describe` | Snapshots the cluster and decides whether it is safe to drill | No |
| `failover` | Promotes a reader, or declines when the drill is not armed | Yes, only when armed |
| `poll` | Checks once whether the promotion has finished, and how long it has taken | No |
| `verify` | Confirms the cluster came back whole, not merely available | No |
| `report` | Publishes metrics and the notification, and returns the pass/fail bit | No |

Splitting the drill into steps is what makes each one separately retried,
separately timed, and separately visible in the execution history when it fails.
A single long-running invocation would report "the drill failed" and leave the
question of which part.

## Blast radius

The only mutating call this function can make is `FailoverDBCluster`, and only
when `ALLOW_FAILOVER` is set. Everything else is a describe, a metric, or a
notification. The execution role reflects that: permission to fail over is
granted only to an armed drill, so an armed deployment is visible in IAM and not
only in an environment variable.

## Declining to drill

A scheduled drill has to be able to say no. It declines when:

- the cluster has fewer members than `MINIMUM_MEMBERS`, because
  `FailoverDBCluster` on a single-instance cluster reboots that instance — an
  outage with no failover in it;
- the cluster is not `available`, because it is already doing something and
  adding a promotion to that is not a controlled experiment;
- a member is not `available`, because promoting into a cluster that is already
  one member short removes the redundancy the drill exists to prove.

A declined drill ends the execution normally and publishes `DrillDeclined`. It
is a fact about the cluster, not a broken drill — but a drill that keeps
declining is not exercising anything, which is why the metric has its own alarm.

## What the reported number means

`FailoverSeconds` is **control-plane recovery**: from the promotion request
until the cluster is `available` behind a different, healthy writer.

It is not the interval a client experienced. That also includes re-resolving the
writer endpoint — the DNS name does not change, but what it resolves to does —
and the client's own connection-pool recovery. Measuring that honestly needs a
connection from inside the VPC and an engine driver; this function is
deliberately control-plane only and dependency-free. RDS Proxy is what shortens
the client-visible half, by absorbing the reconnect rather than passing it on.

## The drill does not fail back

After a successful drill the former writer is a reader and the cluster is in a
mirrored but equally valid state. Failing back to restore cosmetic symmetry
would mean a second promotion, doubling the disruption for no gain in
resilience: promotion tiers decide who wins the next real event regardless of
who happens to be writing now.

## Environment

| Variable | Default | Purpose |
|---|---|---|
| `CLUSTER_IDENTIFIER` | — | Cluster to drill, when the event does not name one |
| `ALLOW_FAILOVER` | `false` | Arms the drill. Unset, every step runs except the promotion |
| `TARGET_INSTANCE` | unset | Promote this member specifically; unset lets Aurora choose by promotion tier |
| `MINIMUM_MEMBERS` | `2` | Members required before a drill will proceed |
| `MAX_POLL_ATTEMPTS` | `40` | Polls before the drill is reported as timed out |
| `METRIC_NAMESPACE` | `Database/FailoverDrill` | Namespace the drill metrics are published to |
| `SNS_TOPIC_ARN` | unset | Topic the report is published to; unset logs it instead |
| `LOG_LEVEL` | `INFO` | Python log level |

## Choosing a target

Leaving `TARGET_INSTANCE` unset is the default because it reproduces a real
event: Aurora promotes the reader with the lowest promotion tier. Naming a
target is for the drill whose point is that a *particular* member can take
over — a reader in a second Availability Zone, say. Naming the current writer is
rejected rather than attempted.
