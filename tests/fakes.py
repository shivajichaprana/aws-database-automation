"""In-memory stand-ins for the three AWS clients the drill uses.

These are deliberately small and deliberately strict. They model the parts of
the RDS, CloudWatch and SNS responses the handler actually reads, and they
raise on the shapes the handler is not allowed to send — an unnamed cluster, a
paginator called without its filter — so that a test which passes is evidence
about the handler rather than about the fake being permissive.

Recording clients keep every call, because several of the properties worth
asserting are about calls that must NOT happen: an unarmed drill must not
request a promotion, and a drill with no topic configured must not publish.
"""

from __future__ import annotations

from typing import Any, Dict, Iterable, Iterator, List, Optional


class FakeClientError(RuntimeError):
    """Raised by a fake asked to do something the real client would reject."""


def member(
    identifier: str,
    *,
    is_writer: bool = False,
    promotion_tier: Optional[int] = 1,
) -> Dict[str, Any]:
    """One entry of a cluster's DBClusterMembers list."""
    return {
        "DBInstanceIdentifier": identifier,
        "IsClusterWriter": is_writer,
        "PromotionTier": promotion_tier,
    }


def instance(
    identifier: str,
    *,
    status: str = "available",
    availability_zone: str = "us-east-1a",
    instance_class: str = "db.r6g.large",
) -> Dict[str, Any]:
    """One entry of a describe_db_instances page."""
    return {
        "DBInstanceIdentifier": identifier,
        "DBInstanceStatus": status,
        "AvailabilityZone": availability_zone,
        "DBInstanceClass": instance_class,
    }


class _InstancePaginator:
    def __init__(self, pages: List[List[Dict[str, Any]]], cluster_identifier: str) -> None:
        self._pages = pages
        self._cluster_identifier = cluster_identifier

    def paginate(self, **kwargs: Any) -> Iterator[Dict[str, Any]]:
        filters = kwargs.get("Filters")
        if not filters:
            raise FakeClientError(
                "describe_db_instances was paginated without a filter, which would "
                "read every instance in the account"
            )
        names = {f.get("Name") for f in filters}
        if "db-cluster-id" not in names:
            raise FakeClientError(f"unexpected filter names: {sorted(names)}")
        values: List[str] = []
        for entry in filters:
            values.extend(entry.get("Values", []))
        if self._cluster_identifier not in values:
            # Filtered on a different cluster: the real API returns nothing.
            yield {"DBInstances": []}
            return
        for page in self._pages:
            yield {"DBInstances": page}


class FakeRDS:
    """A cluster and its members, served the way the RDS API serves them.

    The cluster description says who is writing; the instance description says
    whether each member is healthy. Keeping them separate here matters, because
    the handler reads them separately and degrades when the second one fails.
    """

    def __init__(
        self,
        cluster_identifier: str,
        *,
        status: str = "available",
        members: Optional[List[Dict[str, Any]]] = None,
        instances: Optional[List[Dict[str, Any]]] = None,
        engine: str = "aurora-postgresql",
        endpoint: str = "cluster.example.invalid",
        reader_endpoint: Optional[str] = "cluster-ro.example.invalid",
        instance_pages: Optional[List[List[Dict[str, Any]]]] = None,
        instances_raise: bool = False,
        exists: bool = True,
    ) -> None:
        self.cluster_identifier = cluster_identifier
        self.status = status
        self.members = list(members or [])
        self.engine = engine
        self.endpoint = endpoint
        self.reader_endpoint = reader_endpoint
        self.instances_raise = instances_raise
        self.exists = exists
        if instance_pages is not None:
            self._instance_pages = instance_pages
        else:
            self._instance_pages = [list(instances or [])]
        self.failover_calls: List[Dict[str, Any]] = []
        self.describe_cluster_calls = 0

    # -- API surface ------------------------------------------------------

    def describe_db_clusters(self, **kwargs: Any) -> Dict[str, Any]:
        self.describe_cluster_calls += 1
        requested = kwargs.get("DBClusterIdentifier")
        if not requested:
            raise FakeClientError("describe_db_clusters was called without an identifier")
        if not self.exists or requested != self.cluster_identifier:
            return {"DBClusters": []}
        return {
            "DBClusters": [
                {
                    "DBClusterIdentifier": self.cluster_identifier,
                    "Status": self.status,
                    "Engine": self.engine,
                    "Endpoint": self.endpoint,
                    "ReaderEndpoint": self.reader_endpoint,
                    "DBClusterMembers": self.members,
                }
            ]
        }

    def get_paginator(self, operation: str) -> _InstancePaginator:
        if operation != "describe_db_instances":
            raise FakeClientError(f"unexpected paginator: {operation}")
        if self.instances_raise:
            raise FakeClientError("describe_db_instances is unavailable")
        return _InstancePaginator(self._instance_pages, self.cluster_identifier)

    def failover_db_cluster(self, **kwargs: Any) -> Dict[str, Any]:
        if "DBClusterIdentifier" not in kwargs:
            raise FakeClientError("failover_db_cluster was called without a cluster")
        self.failover_calls.append(dict(kwargs))
        return {"DBCluster": {"DBClusterIdentifier": kwargs["DBClusterIdentifier"]}}

    # -- helpers used by tests -------------------------------------------

    def promote(self, identifier: str) -> None:
        """Move the writer flag, as a completed failover would."""
        found = False
        for entry in self.members:
            entry["IsClusterWriter"] = entry["DBInstanceIdentifier"] == identifier
            found = found or entry["DBInstanceIdentifier"] == identifier
        if not found:
            raise FakeClientError(f"{identifier} is not a member of this cluster")


class RecordingCloudWatch:
    def __init__(self, raises: bool = False) -> None:
        self.calls: List[Dict[str, Any]] = []
        self.raises = raises

    def put_metric_data(self, **kwargs: Any) -> Dict[str, Any]:
        if self.raises:
            raise FakeClientError("metric publication is unavailable")
        if "Namespace" not in kwargs or "MetricData" not in kwargs:
            raise FakeClientError("put_metric_data needs a namespace and metric data")
        self.calls.append(dict(kwargs))
        return {}

    @property
    def metrics(self) -> Dict[str, float]:
        """Every published metric, flattened to name -> value."""
        flattened: Dict[str, float] = {}
        for call in self.calls:
            for datum in call["MetricData"]:
                flattened[datum["MetricName"]] = datum["Value"]
        return flattened


class RecordingSNS:
    def __init__(self) -> None:
        self.calls: List[Dict[str, Any]] = []

    def publish(self, **kwargs: Any) -> Dict[str, Any]:
        for required in ("TopicArn", "Message"):
            if required not in kwargs:
                raise FakeClientError(f"publish needs {required}")
        self.calls.append(dict(kwargs))
        return {"MessageId": "00000000-0000-0000-0000-000000000000"}


def install(module: Any, **clients: Any) -> None:
    """Inject fakes into the handler's lazy client cache."""
    for service, client in clients.items():
        module._CLIENTS[service] = client


def healthy_cluster(
    identifier: str = "orders",
    *,
    writer: str = "orders-1",
    readers: Iterable[str] = ("orders-2",),
    zones: Optional[Dict[str, str]] = None,
) -> FakeRDS:
    """The common case: one writer, one or more healthy readers."""
    zones = zones or {}
    names = [writer, *readers]
    members = [
        member(name, is_writer=(name == writer), promotion_tier=index)
        for index, name in enumerate(names)
    ]
    instances = [
        instance(name, availability_zone=zones.get(name, f"us-east-1{chr(97 + index)}"))
        for index, name in enumerate(names)
    ]
    return FakeRDS(identifier, members=members, instances=instances)
