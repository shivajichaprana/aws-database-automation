# backup

An AWS Backup vault, plan and selection for an Aurora cluster: the copy of the
data that is meant to outlive the cluster.

## What it creates

| Resource | Purpose |
|---|---|
| Backup vault and KMS key | Where recovery points live, and the key they are re-encrypted with |
| Vault lock configuration | Optional retention floor and ceiling, in governance or compliance mode |
| Backup plan | The rules: when a backup runs, how long it is kept, whether it is copied |
| Backup selection | Binds the cluster to the plan, by explicit ARN |
| IAM role | What AWS Backup assumes to run backup and restore jobs |
| Vault notifications | Job events published to a topic |
| CloudWatch alarms | Job counts, as the aggregate view behind the notifications |

## This is not the cluster's automated backups

Aurora's own `backup_retention_period` gives point-in-time restore for the
cluster **that exists**, and those backups are deleted with it. They answer "undo
the last few hours". They do not answer "the cluster was deleted", "the account
was compromised", or "produce the state of the database last March".

A vault answers those. Its recovery points survive the cluster, can be locked
against deletion by anyone including the account root, and can be copied into
another region or another account. Both mechanisms are worth having and they are
not substitutes.

## Two rules, doing different jobs

| Rule | Schedule | Retention | Why |
|---|---|---|---|
| `daily` | `cron(0 5 ? * * *)` | 35 days | Enables continuous backup — the mechanism point-in-time restore is made of, bounded by the service at 35 days |
| `monthly` | `cron(0 6 1 * ? *)` | 365 days | An ordinary snapshot for the horizon that outlives an operational mistake |

At most one rule may enable continuous backup: point-in-time recovery is a single
window over the resource, not one per rule. That is checked at plan time.

**Cold storage is deliberately not offered.** Its tiering rules do not apply
uniformly across resource types, and a rule that sets a transition which never
happens is accepted at plan time and quietly does nothing. The module offers only
the lifecycle control whose effect is unambiguous.

## The windows are not what they look like

Both windows are measured from the **scheduled** time, not from the moment the
job starts:

- `start_window_minutes` — a job that has not begun within it is skipped, not
  queued. The service floor is 60.
- `completion_window_minutes` — must be the larger of the two, which is checked
  at plan time.

## Vault Lock

`vault_lock` is null by default. Setting it applies a retention floor and
ceiling:

- **Governance mode** — omit `changeable_for_days`. Enforced, but removable by a
  principal holding the permission.
- **Compliance mode** — set `changeable_for_days` (minimum 3). Once that grace
  period elapses the lock is **irreversible**: no principal in the account,
  including the account root and AWS Support, can shorten retention, delete a
  recovery point early, or delete the vault.

The window has to span every rule's retention, and the module refuses to apply a
lock that does not. A lock whose window excludes a rule is accepted by the
service and then rejects every backup job the plan runs afterwards — a failure
that arrives days later and looks like the schedule quietly stopping.

## Destroying

`force_destroy` is off. A vault holding recovery points refuses to be deleted,
and that refusal is the vault working: the backups are meant to survive the
configuration that created them, including a `destroy` run against the wrong
workspace. Turning it on is a decision to accept that.

## Keys

A recovery point is not the cluster's snapshot moved somewhere else — it is
**re-encrypted with the vault's key**. That makes this key, rather than the
cluster's, the one governing the copy intended to outlive the cluster, including
after the cluster and its key are gone. Deleting it makes every recovery point in
the vault unreadable, which is why `kms_deletion_window_days` is an input rather
than a default nobody reads.

The key admits the backup role **by predicted ARN**, through an account-root
principal narrowed with `aws:PrincipalArn`, so the key does not have to wait for
the role it grants. Reading an encrypted cluster also means using the cluster's
key, which is why `source_kms_key_arns` exists; the role is granted exactly those
keys and no others.

The trust policy carries no confused-deputy condition. The guards used elsewhere
in this repository rest on a context key the calling service is documented to
populate, and rather than assume one here the boundary is drawn where it can be
verified: the key policy admits this role and nothing else, and the selection
names one cluster explicitly.

## Two routes for a failure, on purpose

`aws_backup_vault_notifications` publishes the detail of an individual failed
job. The CloudWatch alarms publish the count. Both exist because a backup that
silently stopped running looks exactly like a backup with nothing to do, and
because the notification path is itself something that can break.

If the topic is encrypted, its **topic policy and its key policy** both have to
admit `backup.amazonaws.com`. Neither omission produces an error: the
configuration is accepted and the notifications are discarded. The monitoring
module in this repository builds both policies from one list for that reason.

The alarms are not created when `alarm_actions` is empty — an alarm that notifies
nobody is decoration — and the `unalarmed_reason` output says so.

## Usage

```hcl
module "backup" {
  source = "./modules/backup"

  name        = "orders-aurora"
  cluster_arn = module.aurora.cluster_arn

  source_kms_key_arns = compact([module.aurora.kms_key_arn])

  # A copy in another region. The destination vault is not created here: a vault
  # in another region needs a provider aliased to it, and one in another account
  # cannot be created from this one at all.
  copy_destination_vault_arn = "arn:aws:backup:us-west-2:123456789012:backup-vault:orders-aurora-dr"

  vault_lock = {
    min_retention_days = 30
    max_retention_days = 400
  }

  notification_topic_arn = module.monitoring.alert_topic_arn
  alarm_actions          = [module.monitoring.alert_topic_arn]
}
```

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name` | string | — | Prefix for the vault, plan, role and alarms, 3-40 characters |
| `cluster_arn` | string | — | Cluster the plan protects, selected by explicit ARN |
| `backup_rules` | map(object) | daily and monthly | Rules in the plan, keyed by rule name |
| `copy_destination_vault_arn` | string | `null` | Vault every recovery point is copied into |
| `vault_name` | string | `null` | Vault name; null derives one |
| `create_kms_key` | bool | `true` | Encrypt the vault with a managed key |
| `kms_key_arn` | string | `null` | Existing key to encrypt the vault with |
| `kms_deletion_window_days` | number | `30` | Waiting period before key deletion takes effect |
| `force_destroy` | bool | `false` | Let destroy delete the vault and its recovery points |
| `vault_lock` | object | `null` | Retention floor and ceiling, and the mode |
| `backup_role_arn` | string | `null` | Existing role; null creates one |
| `grant_restore_permissions` | bool | `true` | Attach the managed restore policy as well |
| `source_kms_key_arns` | list(string) | `[]` | Keys encrypting the resources being backed up |
| `selection_tags` | list(object) | `[]` | Extra tag conditions selecting further resources |
| `notification_topic_arn` | string | `null` | Topic job events are published to |
| `notification_events` | list(string) | the four failure events | Job events published to the topic |
| `create_job_alarms` | bool | `true` | Alarm on the vault's job counts |
| `alarm_actions` | list(string) | `[]` | Targets notified when a job alarm fires |
| `alarm_period_seconds` | number | `86400` | Evaluation period for the job alarms |
| `tags` | map(string) | `{}` | Tags applied to every resource |

## Outputs

| Name | Description |
|---|---|
| `vault_name` | Vault holding the recovery points |
| `vault_arn` | Vault ARN |
| `vault_kms_key_arn` | Key the recovery points are encrypted with |
| `vault_locked` | `unlocked`, `governance` or `compliance` |
| `plan_id` | Backup plan id |
| `plan_arn` | Backup plan ARN |
| `plan_version` | Plan version, which a recovery point records having been taken under |
| `selection_id` | Selection binding the cluster to the plan |
| `backup_role_arn` | Role AWS Backup assumes |
| `rule_summary` | When each rule runs, how long it keeps, whether it feeds point-in-time restore |
| `point_in_time_window_days` | How far back a point-in-time restore reaches, or null |
| `job_alarm_names` | Job alarm names, by concern |
| `notifications_configured` | Whether job events are published anywhere |
| `unalarmed_reason` | Why the job alarms were not created, or null |
