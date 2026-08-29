"""Aurora failover drill.

A failover that has never been exercised is a claim rather than a capability.
This function performs the individual steps of a scheduled drill, invoked one
step at a time by a state machine so that each step is retried, timed and
recorded independently:

    describe  capture the cluster's shape before anything is touched, and
              decide whether it is safe to drill at all
    failover  promote a reader, or decline to when the drill is not armed
    poll      wait for the promotion to finish, measuring how long it took
    verify    confirm the cluster came back whole, not merely available
    report    publish the measurements and the outcome

Blast radius. The only mutating API call this function can make is
FailoverDBCluster, and only when ALLOW_FAILOVER is set. Everything else is a
describe, a metric, or a notification. The execution role reflects that: the
permission to fail over is granted only to an armed drill, so an armed
deployment is visible in IAM and not only in an environment variable.

What is measured, and what is not. The number reported here is control-plane
recovery: the interval between requesting the promotion and the cluster
returning to `available` behind a different writer. That is not the same as the
interval a client experienced, which also includes DNS re-resolution of the
writer endpoint and the client's own connection-pool recovery. Measuring that
half honestly requires a connection from inside the VPC and an engine driver;
this function is deliberately control-plane only and dependency-free, and the
gap is documented rather than papered over.
"""

from __future__ import annotations

import json
import logging
import os
from datetime import datetime, timezone
from typing import Any, Callable, Dict, List, Optional, Tuple

import boto3

LOGGER = logging.getLogger()
LOGGER.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

# Instance states in which a member is doing useful work. `available` is the
# only healthy steady state; the rest are transitional and mean the cluster is
# still settling from something.
HEALTHY_INSTANCE_STATUS = "available"
HEALTHY_CLUSTER_STATUS = "available"

# Outcomes. SUCCEEDED, REHEARSED and DECLINED all end the execution normally;
# only FAILED and TIMED_OUT mark it as failed, because a cluster that was not
# safe to drill is a fact about the cluster rather than a broken drill.
OUTCOME_SUCCEEDED = "SUCCEEDED"
OUTCOME_REHEARSED = "REHEARSED"
OUTCOME_DECLINED = "DECLINED"
OUTCOME_TIMED_OUT = "TIMED_OUT"
OUTCOME_FAILED = "FAILED"

NON_FAILURE_OUTCOMES = (OUTCOME_SUCCEEDED, OUTCOME_REHEARSED, OUTCOME_DECLINED)

_CLIENTS: Dict[str, Any] = {}


def _client(service: str) -> Any:
    """Return a cached boto3 client.

    Built lazily so the module imports without credentials, which is what lets
    the offline tests exercise the logic without reaching AWS.
    """
    if service not in _CLIENTS:
        _CLIENTS[service] = boto3.client(service)
    return _CLIENTS[service]


# ---------------------------------------------------------------------------
# Environment helpers
# ---------------------------------------------------------------------------


def _env_bool(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


def _env_int(name: str, default: int) -> int:
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    try:
        return int(raw)
    except ValueError:
        LOGGER.warning("%s is not an integer (%r); using %d", name, raw, default)
        return default


def _env_str(name: str, default: Optional[str] = None) -> Optional[str]:
    raw = os.environ.get(name)
    if raw is None or raw.strip() == "":
        return default
    return raw.strip()


# ---------------------------------------------------------------------------
# Time
# ---------------------------------------------------------------------------


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _iso(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def _parse_iso(value: Optional[str]) -> Optional[datetime]:
    """Parse a timestamp this function produced, tolerating the Z suffix."""
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        LOGGER.warning("Could not parse timestamp %r", value)
        return None


def _elapsed_seconds(started: Optional[str], now: Optional[datetime] = None) -> Optional[float]:
    start = _parse_iso(started)
    if start is None:
        return None
    return round(((now or _now()) - start).total_seconds(), 1)


# ---------------------------------------------------------------------------
# Reading the cluster
# ---------------------------------------------------------------------------


def _instance_states(cluster_identifier: str) -> Dict[str, Dict[str, Any]]:
    """Per-member status and Availability Zone, keyed by instance identifier.

    The cluster description names its members and says which one is the writer,
    but not whether each member is healthy. That comes from the instance
    description. A failure here is not fatal to the drill: the member-level
    detail improves the verification but the promotion itself can be judged
    without it, so an error degrades to an empty map and is logged.
    """
    try:
        paginator = _client("rds").get_paginator("describe_db_instances")
        pages = paginator.paginate(
            Filters=[{"Name": "db-cluster-id", "Values": [cluster_identifier]}]
        )
        states: Dict[str, Dict[str, Any]] = {}
        for page in pages:
            for instance in page.get("DBInstances", []):
                identifier = instance.get("DBInstanceIdentifier")
                if not identifier:
                    continue
                states[identifier] = {
                    "status": instance.get("DBInstanceStatus"),
                    "availability_zone": instance.get("AvailabilityZone"),
                    "instance_class": instance.get("DBInstanceClass"),
                }
        return states
    except Exception:  # noqa: BLE001 - degrade rather than fail the drill
        LOGGER.exception("Could not read member instance states; continuing without them")
        return {}


def _describe(cluster_identifier: str) -> Dict[str, Any]:
    """Snapshot the cluster: who is writing, who could take over, is it healthy."""
    response = _client("rds").describe_db_clusters(DBClusterIdentifier=cluster_identifier)
    clusters = response.get("DBClusters", [])
    if not clusters:
        raise RuntimeError(f"Cluster {cluster_identifier} was not found")
    cluster = clusters[0]

    instance_states = _instance_states(cluster_identifier)

    members: List[Dict[str, Any]] = []
    writer: Optional[str] = None
    for member in cluster.get("DBClusterMembers", []):
        identifier = member.get("DBInstanceIdentifier")
        is_writer = bool(member.get("IsClusterWriter"))
        if is_writer:
            writer = identifier
        detail = instance_states.get(identifier, {})
        members.append(
            {
                "identifier": identifier,
                "is_writer": is_writer,
                "promotion_tier": member.get("PromotionTier"),
                "status": detail.get("status"),
                "availability_zone": detail.get("availability_zone"),
            }
        )

    # Sorted by promotion tier so the candidate Aurora would choose on its own
    # is first. Members with no tier reported sort last rather than crashing the
    # comparison against None.
    readers = sorted(
        (m for m in members if not m["is_writer"]),
        key=lambda m: (m["promotion_tier"] is None, m["promotion_tier"], m["identifier"] or ""),
    )

    return {
        "cluster_identifier": cluster_identifier,
        "cluster_status": cluster.get("Status"),
        "engine": cluster.get("Engine"),
        "writer": writer,
        "writer_endpoint": cluster.get("Endpoint"),
        "reader_endpoint": cluster.get("ReaderEndpoint"),
        "members": members,
        "readers": [m["identifier"] for m in readers],
        "member_count": len(members),
        "availability_zones": sorted(
            {m["availability_zone"] for m in members if m["availability_zone"]}
        ),
    }


def _safety_check(snapshot: Dict[str, Any], minimum_members: int) -> Tuple[bool, Optional[str]]:
    """Decide whether this cluster should be drilled right now.

    A drill has to be able to decline, and these are the cases where running it
    would cause an incident rather than rehearse one:

      * Fewer members than required. FailoverDBCluster on a single-instance
        cluster reboots that instance. There is nowhere to fail over to, so the
        drill would be an outage with no failover in it.
      * The cluster is not `available`. It is already doing something —
        modifying, backing up, recovering — and adding a promotion to that is
        not a controlled experiment.
      * A member is not `available`. Promoting into a cluster that is already
        one member short removes the redundancy the drill is supposed to prove.
    """
    status = snapshot.get("cluster_status")
    if status != HEALTHY_CLUSTER_STATUS:
        return False, f"cluster status is {status!r}, not {HEALTHY_CLUSTER_STATUS!r}"

    member_count = snapshot.get("member_count", 0)
    if member_count < minimum_members:
        return False, (
            f"cluster has {member_count} member(s); at least {minimum_members} are required "
            "so that there is somewhere to fail over to"
        )

    if not snapshot.get("writer"):
        return False, "no member is currently the writer"

    unhealthy = [
        m["identifier"]
        for m in snapshot.get("members", [])
        if m.get("status") is not None and m["status"] != HEALTHY_INSTANCE_STATUS
    ]
    if unhealthy:
        return False, f"member(s) not available: {', '.join(sorted(unhealthy))}"

    return True, None


# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------


def action_describe(event: Dict[str, Any]) -> Dict[str, Any]:
    """Capture the pre-drill state and decide whether to proceed."""
    cluster_identifier = _cluster_identifier(event)
    minimum_members = max(2, _env_int("MINIMUM_MEMBERS", 2))

    snapshot = _describe(cluster_identifier)
    safe, reason = _safety_check(snapshot, minimum_members)

    snapshot["safe_to_drill"] = safe
    snapshot["decline_reason"] = reason
    snapshot["observed_at"] = _iso(_now())

    LOGGER.info(
        "Pre-drill state: writer=%s members=%d status=%s safe=%s",
        snapshot.get("writer"),
        snapshot.get("member_count"),
        snapshot.get("cluster_status"),
        safe,
    )
    return snapshot


def _select_target(snapshot: Dict[str, Any], requested: Optional[str]) -> Optional[str]:
    """Resolve the promotion target, or None to let Aurora choose.

    Letting Aurora choose is the default because that is what a real event does:
    it promotes the reader with the lowest promotion tier. Naming a target is
    for the case where the point of the drill is to prove a specific member can
    take over — a reader in another Availability Zone, say.
    """
    if requested is None:
        return None

    identifiers = {m["identifier"] for m in snapshot.get("members", [])}
    if requested not in identifiers:
        raise ValueError(
            f"Requested failover target {requested!r} is not a member of "
            f"{snapshot.get('cluster_identifier')!r}"
        )
    if requested == snapshot.get("writer"):
        raise ValueError(
            f"Requested failover target {requested!r} is already the writer; "
            "name a reader, or leave the target unset to let the service choose"
        )
    return requested


def action_failover(event: Dict[str, Any]) -> Dict[str, Any]:
    """Promote a reader, unless the drill is not armed.

    An unarmed drill is a rehearsal: every step up to the promotion has run, the
    cluster has been judged safe, and a target has been resolved. Only the
    promotion is withheld. That is the shipped default, so applying this
    configuration does not by itself start failing over a live database.
    """
    cluster_identifier = _cluster_identifier(event)
    snapshot = event.get("pre") or _describe(cluster_identifier)
    target = _select_target(snapshot, _env_str("TARGET_INSTANCE"))

    if not _env_bool("ALLOW_FAILOVER", False):
        LOGGER.info("Drill is not armed; the promotion was not requested")
        return {
            "performed": False,
            "reason": "the drill is not armed, so the promotion was rehearsed but not requested",
            "target": target,
            "triggered_at": _iso(_now()),
            "current_writer": snapshot.get("writer"),
        }

    request: Dict[str, Any] = {"DBClusterIdentifier": cluster_identifier}
    if target is not None:
        request["TargetDBInstanceIdentifier"] = target

    triggered_at = _iso(_now())
    _client("rds").failover_db_cluster(**request)
    LOGGER.info(
        "Requested failover of %s (target=%s) at %s",
        cluster_identifier,
        target or "chosen by promotion tier",
        triggered_at,
    )

    return {
        "performed": True,
        "reason": None,
        "target": target,
        "triggered_at": triggered_at,
        "current_writer": snapshot.get("writer"),
    }


def action_poll(event: Dict[str, Any]) -> Dict[str, Any]:
    """Check once whether the promotion has finished.

    Completion is not "the cluster is available" on its own: the cluster is
    briefly still available at the start of a failover, behind the old writer.
    It is available AND a different member is writing AND that member is itself
    available. Requiring all three is what stops the drill from reporting a
    recovery that has not happened yet.
    """
    cluster_identifier = _cluster_identifier(event)
    previous_writer = event.get("previous_writer")
    attempt = int(event.get("attempt", 0)) + 1
    max_attempts = max(1, _env_int("MAX_POLL_ATTEMPTS", 40))

    snapshot = _describe(cluster_identifier)
    writer = snapshot.get("writer")
    writer_status = next(
        (m.get("status") for m in snapshot.get("members", []) if m.get("is_writer")),
        None,
    )

    writer_changed = bool(writer) and writer != previous_writer
    cluster_ready = snapshot.get("cluster_status") == HEALTHY_CLUSTER_STATUS
    writer_ready = writer_status in (None, HEALTHY_INSTANCE_STATUS)
    complete = writer_changed and cluster_ready and writer_ready

    elapsed = _elapsed_seconds(event.get("triggered_at"))

    LOGGER.info(
        "Poll %d/%d: writer=%s (was %s) cluster=%s complete=%s elapsed=%s",
        attempt,
        max_attempts,
        writer,
        previous_writer,
        snapshot.get("cluster_status"),
        complete,
        elapsed,
    )

    return {
        "attempt": attempt,
        "attempts_remaining": max(0, max_attempts - attempt),
        "complete": complete,
        "cluster_status": snapshot.get("cluster_status"),
        "writer": writer,
        "elapsed_seconds": elapsed,
    }


def action_verify(event: Dict[str, Any]) -> Dict[str, Any]:
    """Confirm the cluster came back whole, not merely back.

    A promotion that leaves the old writer stuck rebooting, or that loses a
    member along the way, has technically failed over and has still cost the
    redundancy the cluster was sized for. Each of these is reported as an issue
    rather than folded into a single pass/fail bit, so the report says what is
    wrong and not just that something is.
    """
    cluster_identifier = _cluster_identifier(event)
    pre = event.get("pre") or {}
    snapshot = _describe(cluster_identifier)

    issues: List[str] = []

    writer_before = pre.get("writer")
    writer_after = snapshot.get("writer")
    if not writer_after:
        issues.append("no member is writing after the promotion")
    elif writer_before and writer_after == writer_before:
        issues.append(f"the writer is still {writer_after}; no promotion took effect")

    if snapshot.get("cluster_status") != HEALTHY_CLUSTER_STATUS:
        issues.append(f"cluster status is {snapshot.get('cluster_status')!r}")

    members_before = pre.get("member_count")
    if members_before is not None and snapshot.get("member_count") != members_before:
        issues.append(
            f"the cluster has {snapshot.get('member_count')} member(s), "
            f"down from {members_before} before the drill"
        )

    unhealthy = sorted(
        m["identifier"]
        for m in snapshot.get("members", [])
        if m.get("status") is not None and m["status"] != HEALTHY_INSTANCE_STATUS
    )
    if unhealthy:
        issues.append(f"member(s) not available after the promotion: {', '.join(unhealthy)}")

    # The old writer should now be a healthy reader. A cluster whose former
    # writer never rejoins has half the capacity it had an hour ago, and nothing
    # else in this check would notice.
    if writer_before and writer_before != writer_after:
        rejoined = next(
            (m for m in snapshot.get("members", []) if m["identifier"] == writer_before),
            None,
        )
        if rejoined is None:
            issues.append(f"the former writer {writer_before} is no longer a cluster member")
        elif rejoined.get("status") not in (None, HEALTHY_INSTANCE_STATUS):
            issues.append(
                f"the former writer {writer_before} rejoined with status "
                f"{rejoined.get('status')!r}"
            )

    if snapshot.get("member_count", 0) > 1 and not snapshot.get("reader_endpoint"):
        issues.append("the reader endpoint is not published")

    return {
        "verified": not issues,
        "issues": issues,
        "writer_before": writer_before,
        "writer_after": writer_after,
        "failover_seconds": _elapsed_seconds(event.get("triggered_at")),
        "cluster_status": snapshot.get("cluster_status"),
        "member_count": snapshot.get("member_count"),
        "availability_zones": snapshot.get("availability_zones", []),
    }


# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------


def _metrics(cluster_identifier: str, result: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Build the metric data for one drill.

    DrillsRun is emitted for every terminal outcome, including declined ones,
    because "did the mechanism run" is a different question from "did the
    failover work" and the answers are needed separately.
    """
    outcome = result.get("outcome", OUTCOME_FAILED)
    dimensions = [{"Name": "ClusterIdentifier", "Value": cluster_identifier}]
    timestamp = _now()

    def metric(name: str, value: float, unit: str = "Count") -> Dict[str, Any]:
        return {
            "MetricName": name,
            "Dimensions": dimensions,
            "Timestamp": timestamp,
            "Value": value,
            "Unit": unit,
        }

    data = [
        metric("DrillsRun", 1.0),
        metric("DrillSucceeded", 1.0 if outcome == OUTCOME_SUCCEEDED else 0.0),
        metric("DrillFailed", 1.0 if outcome not in NON_FAILURE_OUTCOMES else 0.0),
        metric("DrillDeclined", 1.0 if outcome == OUTCOME_DECLINED else 0.0),
    ]

    seconds = result.get("failover_seconds")
    if outcome == OUTCOME_SUCCEEDED and isinstance(seconds, (int, float)):
        data.append(metric("FailoverSeconds", float(seconds), unit="Seconds"))

    return data


def _summary(cluster_identifier: str, result: Dict[str, Any]) -> str:
    outcome = result.get("outcome", OUTCOME_FAILED)
    lines = [
        f"Failover drill for {cluster_identifier}: {outcome}",
        "",
    ]

    writer_before = result.get("writer_before")
    writer_after = result.get("writer_after")
    if writer_before or writer_after:
        lines.append(f"Writer before: {writer_before or 'unknown'}")
        lines.append(f"Writer after:  {writer_after or 'unknown'}")

    seconds = result.get("failover_seconds")
    if isinstance(seconds, (int, float)):
        lines.append(f"Control-plane recovery: {seconds:.1f}s")

    detail = result.get("detail")
    if detail:
        lines.append(f"Detail: {detail}")

    error = result.get("error")
    if error:
        lines.append(f"Error: {json.dumps(error, default=str)}")

    issues = result.get("issues") or []
    if issues:
        lines.append("")
        lines.append("Issues:")
        lines.extend(f"  - {issue}" for issue in issues)

    lines.append("")
    lines.append(
        "Recovery is measured on the control plane: promotion requested until the "
        "cluster is available behind a different writer. Client-visible recovery "
        "additionally includes endpoint re-resolution and connection-pool recovery."
    )
    return "\n".join(lines)


def action_report(event: Dict[str, Any]) -> Dict[str, Any]:
    """Publish the measurements and say whether the drill passed."""
    cluster_identifier = _cluster_identifier(event)
    result = dict(event.get("result") or {})
    outcome = result.get("outcome") or OUTCOME_FAILED
    result["outcome"] = outcome

    namespace = _env_str("METRIC_NAMESPACE", "Database/FailoverDrill")
    if namespace:
        try:
            _client("cloudwatch").put_metric_data(
                Namespace=namespace,
                MetricData=_metrics(cluster_identifier, result),
            )
        except Exception:  # noqa: BLE001 - a lost metric must not lose the report
            LOGGER.exception("Could not publish drill metrics to namespace %s", namespace)

    topic_arn = _env_str("SNS_TOPIC_ARN")
    summary = _summary(cluster_identifier, result)
    if topic_arn:
        subject = f"Failover drill {outcome}: {cluster_identifier}"
        _client("sns").publish(
            TopicArn=topic_arn,
            Subject=subject[:100],
            Message=summary,
        )
    else:
        LOGGER.info("No topic configured; the drill report was logged only")

    LOGGER.info("Drill outcome %s for %s", outcome, cluster_identifier)
    return {
        "outcome": outcome,
        "succeeded": outcome in NON_FAILURE_OUTCOMES,
        "cluster_identifier": cluster_identifier,
        "summary": summary,
    }


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

ACTIONS: Dict[str, Callable[[Dict[str, Any]], Dict[str, Any]]] = {
    "describe": action_describe,
    "failover": action_failover,
    "poll": action_poll,
    "verify": action_verify,
    "report": action_report,
}


def _cluster_identifier(event: Dict[str, Any]) -> str:
    identifier = event.get("cluster_identifier") or _env_str("CLUSTER_IDENTIFIER")
    if not identifier:
        raise ValueError(
            "No cluster identifier: pass cluster_identifier in the event or set "
            "CLUSTER_IDENTIFIER in the environment"
        )
    return identifier


def handler(event: Dict[str, Any], context: Any = None) -> Dict[str, Any]:
    """Dispatch one drill step.

    The state machine sends one action per invocation rather than running the
    whole drill in a single call, so each step is separately retried, separately
    timed, and separately visible in the execution history when it goes wrong.
    """
    event = event or {}
    action = event.get("action")
    if action not in ACTIONS:
        raise ValueError(
            f"Unknown action {action!r}; expected one of {', '.join(sorted(ACTIONS))}"
        )
    return ACTIONS[action](event)
