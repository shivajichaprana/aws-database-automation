"""Reading the cluster, and judging whether it is safe to drill.

The snapshot taken here is what every later step is measured against, so a
field that is wrong once is wrong in the safety decision, in the completion
check and in the final report.
"""

from __future__ import annotations

import pytest

from fakes import FakeRDS, healthy_cluster, install, instance, member


class TestDescribe:
    def test_snapshot_reports_the_writer_and_its_readers(self, handler_module):
        rds = healthy_cluster("orders", writer="orders-1", readers=("orders-2", "orders-3"))
        install(handler_module, rds=rds)

        snapshot = handler_module._describe("orders")

        assert snapshot["cluster_identifier"] == "orders"
        assert snapshot["cluster_status"] == "available"
        assert snapshot["writer"] == "orders-1"
        assert snapshot["readers"] == ["orders-2", "orders-3"]
        assert snapshot["member_count"] == 3
        assert snapshot["engine"] == "aurora-postgresql"

    def test_readers_are_ordered_by_promotion_tier(self, handler_module):
        # The first reader is the one Aurora would choose on its own, so the
        # order is a claim about the service's behaviour and not cosmetic.
        rds = FakeRDS(
            "orders",
            members=[
                member("orders-1", is_writer=True, promotion_tier=0),
                member("orders-3", promotion_tier=9),
                member("orders-2", promotion_tier=1),
            ],
            instances=[instance(name) for name in ("orders-1", "orders-2", "orders-3")],
        )
        install(handler_module, rds=rds)

        assert handler_module._describe("orders")["readers"] == ["orders-2", "orders-3"]

    def test_a_member_with_no_tier_sorts_last_instead_of_crashing(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[
                member("orders-1", is_writer=True, promotion_tier=0),
                member("orders-untiered", promotion_tier=None),
                member("orders-2", promotion_tier=5),
            ],
            instances=[
                instance(name) for name in ("orders-1", "orders-2", "orders-untiered")
            ],
        )
        install(handler_module, rds=rds)

        assert handler_module._describe("orders")["readers"] == [
            "orders-2",
            "orders-untiered",
        ]

    def test_member_health_comes_from_the_instance_description(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True), member("orders-2")],
            instances=[
                instance("orders-1", availability_zone="us-east-1a"),
                instance("orders-2", status="rebooting", availability_zone="us-east-1b"),
            ],
        )
        install(handler_module, rds=rds)

        by_id = {m["identifier"]: m for m in handler_module._describe("orders")["members"]}
        assert by_id["orders-1"]["status"] == "available"
        assert by_id["orders-2"]["status"] == "rebooting"
        assert by_id["orders-2"]["availability_zone"] == "us-east-1b"

    def test_availability_zones_are_deduplicated_and_sorted(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[
                member("orders-1", is_writer=True),
                member("orders-2"),
                member("orders-3"),
            ],
            instances=[
                instance("orders-1", availability_zone="us-east-1c"),
                instance("orders-2", availability_zone="us-east-1a"),
                instance("orders-3", availability_zone="us-east-1a"),
            ],
        )
        install(handler_module, rds=rds)

        assert handler_module._describe("orders")["availability_zones"] == [
            "us-east-1a",
            "us-east-1c",
        ]

    def test_paginated_instance_pages_are_all_read(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[
                member("orders-1", is_writer=True),
                member("orders-2"),
                member("orders-3"),
            ],
            instance_pages=[
                [instance("orders-1"), instance("orders-2")],
                [instance("orders-3", status="rebooting")],
            ],
        )
        install(handler_module, rds=rds)

        by_id = {m["identifier"]: m for m in handler_module._describe("orders")["members"]}
        assert by_id["orders-3"]["status"] == "rebooting"

    def test_unreadable_instance_states_degrade_rather_than_fail(self, handler_module):
        # Member-level detail sharpens the verification, but the promotion can
        # still be judged without it, so losing it must not lose the drill.
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True), member("orders-2")],
            instances_raise=True,
        )
        install(handler_module, rds=rds)

        snapshot = handler_module._describe("orders")

        assert snapshot["writer"] == "orders-1"
        assert snapshot["member_count"] == 2
        assert all(m["status"] is None for m in snapshot["members"])
        assert snapshot["availability_zones"] == []

    def test_a_missing_cluster_raises(self, handler_module):
        install(handler_module, rds=FakeRDS("orders", exists=False))
        with pytest.raises(RuntimeError, match="was not found"):
            handler_module._describe("orders")


class TestSafetyCheck:
    def test_a_healthy_multi_member_cluster_is_safe(self, handler_module):
        install(handler_module, rds=healthy_cluster())
        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 2)
        assert safe is True
        assert reason is None

    def test_a_single_member_cluster_is_declined(self, handler_module):
        # A promotion on a single-instance cluster is a reboot: an outage with
        # no failover in it.
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True)],
            instances=[instance("orders-1")],
        )
        install(handler_module, rds=rds)

        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 2)

        assert safe is False
        assert "at least 2" in reason
        assert "1 member" in reason

    def test_a_cluster_that_is_not_available_is_declined(self, handler_module):
        rds = healthy_cluster()
        rds.status = "backing-up"
        install(handler_module, rds=rds)

        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 2)

        assert safe is False
        assert "backing-up" in reason

    def test_an_unhealthy_member_is_declined_and_named(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True), member("orders-2")],
            instances=[instance("orders-1"), instance("orders-2", status="rebooting")],
        )
        install(handler_module, rds=rds)

        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 2)

        assert safe is False
        assert "orders-2" in reason

    def test_a_cluster_with_no_writer_is_declined(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[member("orders-1"), member("orders-2")],
            instances=[instance("orders-1"), instance("orders-2")],
        )
        install(handler_module, rds=rds)

        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 2)

        assert safe is False
        assert "writer" in reason

    def test_unknown_member_health_does_not_block_the_drill(self, handler_module):
        # When the instance description could not be read the statuses are None.
        # Treating unknown as unhealthy would make an RDS hiccup permanently
        # disable the drill.
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True), member("orders-2")],
            instances_raise=True,
        )
        install(handler_module, rds=rds)

        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 2)

        assert safe is True
        assert reason is None

    def test_a_higher_minimum_declines_a_two_member_cluster(self, handler_module):
        install(handler_module, rds=healthy_cluster())
        safe, reason = handler_module._safety_check(handler_module._describe("orders"), 3)
        assert safe is False
        assert "at least 3" in reason
