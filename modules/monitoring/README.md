# monitoring

Alarms and a dashboard for an Aurora cluster, plus the one notification
destination the rest of the deployment publishes to.

## What it creates

| Resource | Purpose |
|---|---|
| CloudWatch alarms | Cluster- and instance-scoped alarms drawn from a fixed catalogue |
| CloudWatch dashboard | Cluster health, per-member saturation, database load and backup jobs |
| SNS topic and KMS key | One destination for alarms, backup job events and drill reports |
| SNS topic policy | Admits the account and the publishing services, since attaching a policy replaces the implicit one |

## The catalogue is the contract

Every alarm this module can create is declared in one table in `alarms.tf`, and
each entry names its **scope** rather than its dimensions. The dimensions are
derived from the scope.

That is the point of the table. An Aurora metric is published against
`DBInstanceIdentifier` or against `DBClusterIdentifier`, never both, and an alarm
carrying the wrong one sits in `INSUFFICIENT_DATA` for ever. On a dashboard that
is indistinguishable from an alarm that has simply never breached — so the
mistake is invisible in exactly the situation the alarm exists for. Naming a
metric here also names its scope, and the two cannot drift apart.

Nothing in the table sets a **unit**, for the same reason by a different route: a
unit that does not match the one the metric is published in produces an alarm
that never evaluates.

## An alarm ships enabled only when its threshold can be stated

Some thresholds are properties of the metric. Others are properties of the
instance class or of the workload, and this module does not know either.

| Ships enabled | Waits for a threshold |
|---|---|
| `cpu-high`, `memory-low`, `local-storage-low`, `serverless-capacity-high`, `replica-lag-high`, `deadlocks-high` | `connections-high`, `read-latency-high`, `write-latency-high`, `db-load-high`, `volume-bytes-used-high` |

A wrong threshold is worse than an absent one: too low and it pages until it is
ignored, too high and it never fires while looking like coverage. So an alarm
with no defensible default is not created until a threshold appears in
`alarm_thresholds` — and every one that is missing is listed in the
`alarms_not_created` output, with the reason, so the gap is visible rather than
silent.

`db-load-high` is the clearest case. Performance Insights reports database load
as average active sessions, and the only meaningful threshold is the member's
vCPU count, which cannot be derived from an instance-class string here.

## The catalogue

| Alarm | Scope | Metric | Default threshold |
|---|---|---|---|
| `cpu-high` | instance | `CPUUtilization` | `85` |
| `memory-low` | instance | `FreeableMemory` | `536870912` |
| `local-storage-low` | instance | `FreeLocalStorage` | `5368709120` |
| `connections-high` | instance | `DatabaseConnections` | none — scales with instance class |
| `read-latency-high` | instance | `ReadLatency` | none — a property of the workload |
| `write-latency-high` | instance | `WriteLatency` | none — a property of the workload |
| `db-load-high` | instance | `DBLoad` | none — set it to the member's vCPU count |
| `serverless-capacity-high` | instance | `ACUUtilization` | `90`, on serverless members only |
| `replica-lag-high` | cluster | `AuroraReplicaLagMaximum` | `1000` |
| `deadlocks-high` | cluster | `Deadlocks` | `1` |
| `volume-bytes-used-high` | cluster | `VolumeBytesUsed` | none — a budget decision |

Entries that read a configuration the cluster does not have — Performance
Insights turned off, no serverless members — are dropped rather than created
against a metric that can never produce a datapoint.

## Missing data, and what it is not

Every alarm treats missing data as **not breaching**, and none of them declare OK
or insufficient-data actions.

A member that has been removed stops publishing, and a removed member is a change
to the configuration rather than a page. A recovery notice from a gauge alarm
says the metric came back under the line, which the graph already says.

## Why the topic has its own key

Alarm notifications and AWS Backup job events are both published by a **service
principal**, not through an IAM role. Neither can publish through the AWS-managed
SNS key, whose policy cannot be edited to admit them.

The failure is quiet. A topic whose key policy omits a publisher accepts the
notification configuration, reports healthy, and delivers nothing. So
`notification_publisher_services` drives the key policy and the topic policy
together — a service needs both grants, and having only one fails in a way that
looks exactly like nothing happening.

The topic policy also spells out the account's own permissions. Attaching a
policy **replaces** the implicit one that let the owning account manage and
publish to its own topic; leaving that statement out would produce a topic nobody
in the account could subscribe to.

## Usage

```hcl
module "monitoring" {
  source = "./modules/monitoring"

  name                 = "orders-aurora"
  cluster_identifier   = module.aurora.cluster_identifier
  instance_identifiers = module.aurora.instance_identifiers

  # The two that cannot be guessed: vCPU count, and the connection ceiling for
  # the chosen instance class.
  alarm_thresholds = {
    db-load-high     = 2
    connections-high = 800
  }

  alert_email_addresses           = ["database-oncall@example.invalid"]
  notification_publisher_services = ["cloudwatch.amazonaws.com", "backup.amazonaws.com"]

  backup_vault_name = "orders-aurora-backup"
}
```

## The dashboard

Widgets are grouped by the question they answer during an incident — is the
cluster keeping up, is any member starved, is replication healthy, did last
night's backup run — and are dropped rather than shipped empty when the metrics
behind them do not exist, because a graph with no line looks like a healthy one.

Widget coordinates are omitted so CloudWatch flows them in declaration order.
Each widget is also carried as an encoded string until the body is assembled: a
metric widget and an alarm widget have different property sets, and
concatenating lists of objects with no common shape asks Terraform to unify two
object types that have none.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name` | string | — | Prefix for alarms, dashboard and topic, 3-47 characters |
| `cluster_identifier` | string | — | Cluster the cluster-scoped alarms are about |
| `instance_identifiers` | map(string) | `{}` | Members, keyed by short name, valued with the metric identifier |
| `has_serverless_members` | bool | `false` | Whether serverless capacity metrics exist |
| `performance_insights_enabled` | bool | `true` | Whether the Performance Insights metrics exist |
| `create_alarms` | bool | `true` | Create the alarm set |
| `alarm_thresholds` | map(number) | `{}` | Thresholds by alarm name, checked against the catalogue |
| `disabled_alarms` | set(string) | `[]` | Alarm names to leave uncreated |
| `alarm_period_seconds` | number | `300` | Evaluation period for every alarm |
| `alarm_evaluation_periods` | number | `3` | Consecutive breaching periods before an alarm fires |
| `additional_alarm_actions` | list(string) | `[]` | Extra targets notified by every alarm |
| `create_dashboard` | bool | `true` | Create the dashboard |
| `dashboard_name` | string | `null` | Dashboard name; null derives one |
| `dashboard_period_seconds` | number | `300` | Widget resolution |
| `backup_vault_name` | string | `null` | Vault graphed alongside the database; null omits the widget |
| `sns_topic_arn` | string | `null` | Existing topic; null creates one |
| `create_kms_key` | bool | `true` | Encrypt the created topic with a managed key |
| `sns_kms_key_arn` | string | `null` | Existing key for the created topic |
| `kms_deletion_window_days` | number | `30` | Waiting period before key deletion takes effect |
| `notification_publisher_services` | list(string) | `["cloudwatch.amazonaws.com"]` | Services admitted by the topic and key policies |
| `alert_email_addresses` | list(string) | `[]` | Addresses subscribed to the created topic |
| `tags` | map(string) | `{}` | Tags applied to every resource |

## Outputs

| Name | Description |
|---|---|
| `alert_topic_arn` | Topic carrying alarm notifications and backup job events |
| `alert_topic_kms_key_arn` | Key encrypting the created topic, or null |
| `cluster_alarm_names` | Cluster-scoped alarm names, by catalogue entry |
| `instance_alarm_names` | Instance-scoped alarm names, by entry and member |
| `alarm_arns` | Every alarm created |
| `alarms_not_created` | Catalogue entries that produced no alarm, and why |
| `alarm_catalogue` | Scope, metric, effective threshold and state for every entry |
| `dashboard_name` | Dashboard name, or null |
| `dashboard_url` | Console link to the dashboard, or null |
