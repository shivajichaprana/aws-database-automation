# failover-testing

A scheduled, measured Aurora failover drill. A state machine judges whether the
cluster is safe to drill, promotes a reader, waits for the promotion to finish,
checks that the cluster came back whole, and publishes what it measured.

## What it creates

| Resource | Purpose |
|---|---|
| Lambda function | Performs one drill step per invocation: describe, failover, poll, verify, report |
| Step Functions state machine | Sequences the steps, retries the safe ones, and records what happened |
| EventBridge rule and role | Starts the drill on a schedule, in UTC |
| SNS topic, KMS key and subscriptions | Carries drill reports and alarm notifications |
| CloudWatch alarms | Six alarms covering drill outcomes and the orchestration itself |
| IAM roles | One for the function, one for the machine, one for the schedule — each scoped to what it invokes |
| Log groups | The function's output and the execution history |

## The drill is created by default and armed by choice

`allow_failover` is off. Unarmed, the drill runs every step and withholds only
the promotion: the cluster is snapshotted, the safety checks are evaluated, a
target is resolved and a report is published with the outcome `REHEARSED`.

The permission follows the flag. An unarmed drill's execution role does not carry
`rds:FailoverDBCluster` at all, so whether a deployment can fail over a
production database is answerable from IAM rather than from an environment
variable. Arming it changes the policy as well as the behaviour, and both appear
in the same plan.

## Declining is a valid outcome

A scheduled drill has to be able to say no, and these are the cases where
running it would cause an incident rather than rehearse one:

| Condition | Why the drill declines |
|---|---|
| Fewer than `minimum_members` members | `FailoverDBCluster` on a single-instance cluster reboots that instance. There is nowhere to fail over to, so the drill would be an outage with no failover in it |
| Cluster is not `available` | It is already modifying, backing up or recovering. Adding a promotion to that is not a controlled experiment |
| A member is not `available` | The cluster is already one member short, and promoting removes the redundancy the drill exists to prove |

A declined drill ends the execution normally and publishes `DrillDeclined`. It is
a fact about the cluster, not a broken drill — but a drill that keeps declining
is exercising nothing, which is why that metric has an alarm of its own.

## Outcomes

| Outcome | Meaning | Execution | `DrillFailed` |
|---|---|---|---|
| `SUCCEEDED` | Promoted, recovered, and came back whole | Succeeds | 0 |
| `REHEARSED` | Every step ran; the drill is not armed, so nothing was promoted | Succeeds | 0 |
| `DECLINED` | The cluster was not safe to drill | Succeeds | 0 |
| `TIMED_OUT` | The writer had not changed before the poll budget ran out | Fails | 1 |
| `FAILED` | A step failed, or the cluster did not come back whole | Fails | 1 |

## What the measurement means

`FailoverSeconds` is **control-plane recovery**: from the promotion request until
the cluster is `available` behind a different, healthy writer.

That is not the interval a client experienced. The writer endpoint's DNS name
does not change during a failover — what it resolves to does — so a client also
waits for re-resolution and for its own pool to recover. Measuring that half
honestly needs a connection from inside the VPC and an engine driver; this module
is deliberately control-plane only and dependency-free, and the gap is documented
rather than papered over. RDS Proxy is what shortens the client-visible half, by
absorbing the reconnect instead of passing it on.

## Two settings that are really one

The poll budget — `poll_interval_seconds` × `max_poll_attempts` — is how long the
drill will wait before calling a failover broken rather than slow. Two other
settings have to sit either side of it, and both are checked at plan time:

- `state_machine_timeout_seconds` must be **longer**, with room for the
  invocations themselves. Otherwise the execution times out first and a slow
  failover is reported as an orchestration failure rather than as the slow
  failover it was.
- `failover_seconds_threshold` must be **shorter**. A threshold above the budget
  can never be crossed, because a failover slow enough to breach it is reported
  as timed out instead — leaving an alarm that is permanently silent and looks
  like a passing signal.

## Usage

```hcl
module "failover_testing" {
  source = "./modules/failover-testing"

  name               = "orders-aurora"
  cluster_identifier = module.aurora.cluster_identifier
  cluster_arn        = module.aurora.cluster_arn

  # Arm it once you have watched a rehearsal produce the report you expect.
  allow_failover = false

  schedule_expression        = "cron(0 3 ? * TUE *)"
  failover_seconds_threshold = 90

  alert_email_addresses = ["database-oncall@example.invalid"]
}
```

Running one outside the schedule:

```bash
aws stepfunctions start-execution \
  --state-machine-arn "$(terraform output -raw failover_drill_state_machine_arn)" \
  --input '{"source":"manual"}'
```

The machine reads the cluster from its own definition rather than from the
execution input, so a drill started by hand behaves identically to a scheduled
one.

## Why a state machine rather than one function

The interesting failures are per-step: a promotion requested but never finished,
a verification that found the cluster short a member, a report that could not be
published. Each is a separate state with its own retry policy and its own line in
the execution history. A single long invocation would report that the drill
failed and leave open the question of which part.

One state is deliberately **not** retried. `TriggerFailover` performs the only
non-idempotent call in the drill, and a retried transport error there would
promote a second time — which on a two-member cluster means failing straight
back, doubling the disruption for a step that may well have succeeded.

Every path, including the declined and failed ones, arrives at the same reporting
state. A drill that declined is reported exactly as loudly as one that passed.

## Alarms

| Alarm | Fires when |
|---|---|
| `drill-failed` | A drill did not pass: the promotion did not complete, or the cluster did not come back whole |
| `drill-declined` | The cluster was not safe to drill |
| `failover-slow` | The cluster failed over, more slowly than `failover_seconds_threshold` |
| `orchestration-failed` | An execution ended in failure |
| `orchestration-timed-out` | An execution hit its timeout without reporting either way |
| `schedule-delivery-failed` | The schedule fired but the drill could not be started |

### The alarm that is deliberately absent

There is no "the drill has stopped running" alarm, because an alarm inside the
drill cannot distinguish a schedule that stopped firing from one that has not
fired yet, and an alarm's evaluation period is capped at one day while the drill
runs weekly.

The detection route is the plan. The rule is managed by this configuration, so a
rule disabled by hand is drift, and drift is what reports it. If you want a
tighter signal than your plan cadence, alarm on the schedule's own invocation
metrics from outside this module.

### Why the topic has its own key

CloudWatch alarms publish to this topic as a service principal, and an alarm
cannot publish through the AWS-managed SNS key: that key's policy cannot be
edited to admit `cloudwatch.amazonaws.com`, so the notification fails with an
access denial while the alarm still changes state. A topic that looks encrypted
and silently loses its alarm notifications is worse than either alternative, so
`create_kms_key` defaults to on and the key grants exactly that principal.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name` | string | — | Prefix for the drill's own resources, 3-35 characters |
| `cluster_identifier` | string | — | Cluster the drill exercises |
| `cluster_arn` | string | — | Cluster ARN, used to scope the failover permission |
| `allow_failover` | bool | `false` | Arm the drill |
| `target_instance_identifier` | string | `null` | Member to promote; null lets Aurora choose |
| `minimum_members` | number | `2` | Members required before the drill proceeds |
| `poll_interval_seconds` | number | `15` | Seconds between polls |
| `max_poll_attempts` | number | `40` | Polls before the drill is reported as timed out |
| `enable_schedule` | bool | `true` | Run the drill on a schedule |
| `schedule_expression` | string | `cron(0 3 ? * TUE *)` | When the drill runs, in UTC |
| `state_machine_timeout_seconds` | number | `1800` | Ceiling on one execution |
| `state_machine_log_level` | string | `ALL` | Execution logging level |
| `enable_xray_tracing` | bool | `true` | Trace executions and the function |
| `lambda_timeout_seconds` | number | `60` | Function timeout |
| `lambda_memory_size` | number | `256` | Function memory in MB |
| `lambda_role_arn` | string | `null` | Existing function role; null creates a scoped one |
| `state_machine_role_arn` | string | `null` | Existing machine role; null creates a scoped one |
| `log_retention_days` | number | `90` | Retention for both log groups |
| `log_kms_key_arn` | string | `null` | Key encrypting the log groups |
| `metric_namespace` | string | `Database/FailoverDrill` | Namespace for the drill metrics |
| `sns_topic_arn` | string | `null` | Existing topic; null creates one |
| `sns_kms_key_arn` | string | `null` | Key encrypting the created topic |
| `create_kms_key` | bool | `true` | Create a key the alarms can publish through |
| `alert_email_addresses` | list(string) | `[]` | Addresses subscribed to the created topic |
| `create_alarms` | bool | `true` | Create the alarm set |
| `failover_seconds_threshold` | number | `120` | Recovery time above which a passing drill still pages |
| `alarm_period_seconds` | number | `86400` | Alarm evaluation period, capped at one day by CloudWatch |
| `additional_alarm_actions` | list(string) | `[]` | Extra targets notified by every alarm |
| `tags` | map(string) | `{}` | Tags applied to every resource |

## Outputs

| Name | Description |
|---|---|
| `state_machine_arn` | Drill state machine |
| `state_machine_name` | Drill state machine name |
| `function_name` | Function performing the drill steps |
| `function_arn` | ARN of the drill function |
| `armed` | Whether the drill will actually promote |
| `poll_budget_seconds` | How long the drill waits before calling a failover broken |
| `alert_topic_arn` | Topic carrying reports and alarm notifications |
| `notification_key_arn` | Key encrypting the topic, or null |
| `metric_namespace` | Namespace the measurements are published to |
| `metric_names` | Metrics the drill publishes |
| `alarm_names` | Alarm names, keyed by concern |
| `schedule_rule_name` | Rule starting the drill, or null |
| `lambda_role_arn` | Role the function assumes |
| `state_machine_role_arn` | Role the machine assumes |
| `schedule_role_arn` | Role EventBridge assumes, or null |
| `function_log_group_name` | Log group holding the function's output |
| `execution_log_group_name` | Log group holding the execution history |

## Note on the function source

The deployment package is built from `lambda/failover-tester/` at the root of
this repository, which the module reads through a relative path. The module is
part of this repository rather than a standalone one, and consuming it from
somewhere else would need that source vendored alongside it.
