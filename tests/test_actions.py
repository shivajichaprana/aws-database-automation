"""The five drill steps.

The properties worth protecting here are mostly about restraint: an unarmed
drill must not promote anything, a poll must not call a recovery finished
before it is, and a verification must notice a cluster that came back smaller
than it started.
"""

from __future__ import annotations

import pytest

from fakes import FakeRDS, RecordingCloudWatch, RecordingSNS, healthy_cluster
from fakes import install, instance, member


def _snapshot(handler_module, rds):
    install(handler_module, rds=rds)
    return handler_module.action_describe({"cluster_identifier": rds.cluster_identifier})


class TestActionDescribe:
    def test_carries_the_safety_verdict_and_an_observation_time(self, handler_module):
        snapshot = _snapshot(handler_module, healthy_cluster())

        assert snapshot["safe_to_drill"] is True
        assert snapshot["decline_reason"] is None
        assert snapshot["observed_at"].endswith("Z")

    def test_the_minimum_member_count_cannot_be_lowered_below_two(
        self, handler_module, monkeypatch
    ):
        # Two is the point below which a promotion stops being a failover, so
        # the environment can raise the bar but not lower it.
        monkeypatch.setenv("MINIMUM_MEMBERS", "1")
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True)],
            instances=[instance("orders-1")],
        )

        snapshot = _snapshot(handler_module, rds)

        assert snapshot["safe_to_drill"] is False
        assert "at least 2" in snapshot["decline_reason"]

    def test_the_cluster_identifier_may_come_from_the_environment(
        self, handler_module, monkeypatch
    ):
        monkeypatch.setenv("CLUSTER_IDENTIFIER", "orders")
        install(handler_module, rds=healthy_cluster())

        assert handler_module.action_describe({})["cluster_identifier"] == "orders"

    def test_no_identifier_anywhere_is_an_error(self, handler_module):
        install(handler_module, rds=healthy_cluster())
        with pytest.raises(ValueError, match="No cluster identifier"):
            handler_module.action_describe({})


class TestActionFailover:
    def test_an_unarmed_drill_rehearses_without_promoting(self, handler_module):
        # This is the shipped default and the single most important assertion
        # in the suite: applying the configuration must not start failing over
        # a live database.
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)

        result = handler_module.action_failover(
            {"cluster_identifier": "orders", "pre": pre}
        )

        assert result["performed"] is False
        assert rds.failover_calls == []
        assert "not armed" in result["reason"]
        assert result["current_writer"] == "orders-1"
        assert result["triggered_at"].endswith("Z")

    def test_an_armed_drill_requests_the_promotion(self, handler_module, monkeypatch):
        monkeypatch.setenv("ALLOW_FAILOVER", "true")
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)

        result = handler_module.action_failover(
            {"cluster_identifier": "orders", "pre": pre}
        )

        assert result["performed"] is True
        assert result["reason"] is None
        assert rds.failover_calls == [{"DBClusterIdentifier": "orders"}]

    def test_no_target_lets_the_service_choose(self, handler_module, monkeypatch):
        # Omitting the target is what makes the drill resemble a real event:
        # Aurora promotes the reader with the lowest promotion tier.
        monkeypatch.setenv("ALLOW_FAILOVER", "true")
        rds = healthy_cluster(readers=("orders-2", "orders-3"))
        pre = _snapshot(handler_module, rds)

        result = handler_module.action_failover(
            {"cluster_identifier": "orders", "pre": pre}
        )

        assert result["target"] is None
        assert "TargetDBInstanceIdentifier" not in rds.failover_calls[0]

    def test_a_named_target_is_passed_through(self, handler_module, monkeypatch):
        monkeypatch.setenv("ALLOW_FAILOVER", "true")
        monkeypatch.setenv("TARGET_INSTANCE", "orders-3")
        rds = healthy_cluster(readers=("orders-2", "orders-3"))
        pre = _snapshot(handler_module, rds)

        result = handler_module.action_failover(
            {"cluster_identifier": "orders", "pre": pre}
        )

        assert result["target"] == "orders-3"
        assert rds.failover_calls[0]["TargetDBInstanceIdentifier"] == "orders-3"

    def test_a_target_that_is_not_a_member_is_refused(self, handler_module, monkeypatch):
        monkeypatch.setenv("ALLOW_FAILOVER", "true")
        monkeypatch.setenv("TARGET_INSTANCE", "orders-99")
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)

        with pytest.raises(ValueError, match="not a member"):
            handler_module.action_failover({"cluster_identifier": "orders", "pre": pre})
        assert rds.failover_calls == []

    def test_naming_the_current_writer_as_the_target_is_refused(
        self, handler_module, monkeypatch
    ):
        monkeypatch.setenv("ALLOW_FAILOVER", "true")
        monkeypatch.setenv("TARGET_INSTANCE", "orders-1")
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)

        with pytest.raises(ValueError, match="already the writer"):
            handler_module.action_failover({"cluster_identifier": "orders", "pre": pre})
        assert rds.failover_calls == []

    def test_the_target_is_resolved_even_when_the_drill_is_unarmed(
        self, handler_module, monkeypatch
    ):
        # A rehearsal that skipped target resolution would hide a misconfigured
        # target until the run that actually mattered.
        monkeypatch.setenv("TARGET_INSTANCE", "orders-99")
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)

        with pytest.raises(ValueError, match="not a member"):
            handler_module.action_failover({"cluster_identifier": "orders", "pre": pre})

    def test_a_missing_snapshot_is_re_read_rather_than_assumed(self, handler_module):
        rds = healthy_cluster()
        install(handler_module, rds=rds)

        result = handler_module.action_failover({"cluster_identifier": "orders"})

        assert result["current_writer"] == "orders-1"
        assert rds.describe_cluster_calls == 1


class TestActionPoll:
    def _poll(self, handler_module, rds, **event):
        install(handler_module, rds=rds)
        payload = {"cluster_identifier": "orders", "previous_writer": "orders-1"}
        payload.update(event)
        return handler_module.action_poll(payload)

    def test_an_unchanged_writer_is_not_complete(self, handler_module):
        # The cluster is briefly still available at the start of a failover,
        # behind the old writer. Reporting that as done would report a recovery
        # that has not happened.
        result = self._poll(handler_module, healthy_cluster())

        assert result["complete"] is False
        assert result["writer"] == "orders-1"
        assert result["attempt"] == 1

    def test_a_changed_writer_on_an_available_cluster_is_complete(self, handler_module):
        rds = healthy_cluster()
        rds.promote("orders-2")

        result = self._poll(handler_module, rds)

        assert result["complete"] is True
        assert result["writer"] == "orders-2"

    def test_a_changed_writer_on_a_busy_cluster_is_not_complete(self, handler_module):
        rds = healthy_cluster()
        rds.promote("orders-2")
        rds.status = "modifying"

        assert self._poll(handler_module, rds)["complete"] is False

    def test_a_changed_but_unhealthy_writer_is_not_complete(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[member("orders-1"), member("orders-2", is_writer=True)],
            instances=[
                instance("orders-1"),
                instance("orders-2", status="rebooting"),
            ],
        )

        assert self._poll(handler_module, rds)["complete"] is False

    def test_the_attempt_counter_advances_and_the_budget_shrinks(
        self, handler_module, monkeypatch
    ):
        monkeypatch.setenv("MAX_POLL_ATTEMPTS", "5")

        result = self._poll(handler_module, healthy_cluster(), attempt=3)

        assert result["attempt"] == 4
        assert result["attempts_remaining"] == 1

    def test_the_budget_never_goes_negative(self, handler_module, monkeypatch):
        # The machine's Choice compares attempts_remaining against zero, so a
        # negative value would loop past the budget instead of timing out.
        monkeypatch.setenv("MAX_POLL_ATTEMPTS", "2")

        result = self._poll(handler_module, healthy_cluster(), attempt=9)

        assert result["attempts_remaining"] == 0

    def test_elapsed_time_is_measured_from_the_promotion_request(self, handler_module):
        triggered = handler_module._iso(handler_module._now())

        result = self._poll(handler_module, healthy_cluster(), triggered_at=triggered)

        assert result["elapsed_seconds"] is not None
        assert result["elapsed_seconds"] >= 0

    def test_a_missing_trigger_time_reports_unknown_elapsed(self, handler_module):
        assert self._poll(handler_module, healthy_cluster())["elapsed_seconds"] is None


class TestActionVerify:
    def _verify(self, handler_module, rds, pre, **event):
        install(handler_module, rds=rds)
        payload = {"cluster_identifier": "orders", "pre": pre}
        payload.update(event)
        return handler_module.action_verify(payload)

    def test_a_clean_promotion_verifies(self, handler_module):
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)
        rds.promote("orders-2")

        result = self._verify(handler_module, rds, pre)

        assert result["verified"] is True
        assert result["issues"] == []
        assert result["writer_before"] == "orders-1"
        assert result["writer_after"] == "orders-2"

    def test_an_unchanged_writer_is_reported(self, handler_module):
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)

        result = self._verify(handler_module, rds, pre)

        assert result["verified"] is False
        assert any("no promotion took effect" in issue for issue in result["issues"])

    def test_a_lost_member_is_reported(self, handler_module):
        # A promotion that costs a member has failed over and still left the
        # cluster with less redundancy than it was sized for.
        rds = healthy_cluster(readers=("orders-2", "orders-3"))
        pre = _snapshot(handler_module, rds)
        rds.promote("orders-2")
        rds.members = [m for m in rds.members if m["DBInstanceIdentifier"] != "orders-3"]

        result = self._verify(handler_module, rds, pre)

        assert result["verified"] is False
        assert any("down from 3" in issue for issue in result["issues"])

    def test_a_former_writer_that_never_rejoins_is_reported(self, handler_module):
        rds = healthy_cluster(readers=("orders-2", "orders-3"))
        pre = _snapshot(handler_module, rds)
        rds.promote("orders-2")
        rds.members = [m for m in rds.members if m["DBInstanceIdentifier"] != "orders-1"]

        result = self._verify(handler_module, rds, pre)

        assert any("no longer a cluster member" in issue for issue in result["issues"])

    def test_a_former_writer_that_rejoins_unhealthy_is_reported(self, handler_module):
        rds = FakeRDS(
            "orders",
            members=[member("orders-1", is_writer=True), member("orders-2")],
            instances=[instance("orders-1"), instance("orders-2")],
        )
        pre = _snapshot(handler_module, rds)
        rds.promote("orders-2")
        rds._instance_pages = [
            [instance("orders-1", status="rebooting"), instance("orders-2")]
        ]

        result = self._verify(handler_module, rds, pre)

        assert result["verified"] is False
        assert any("rejoined with status" in issue for issue in result["issues"])

    def test_a_cluster_that_is_not_available_is_reported(self, handler_module):
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)
        rds.promote("orders-2")
        rds.status = "modifying"

        result = self._verify(handler_module, rds, pre)

        assert any("modifying" in issue for issue in result["issues"])

    def test_a_missing_reader_endpoint_is_reported(self, handler_module):
        rds = healthy_cluster()
        pre = _snapshot(handler_module, rds)
        rds.promote("orders-2")
        rds.reader_endpoint = None

        result = self._verify(handler_module, rds, pre)

        assert any("reader endpoint" in issue for issue in result["issues"])

    def test_several_problems_are_all_reported(self, handler_module):
        # The report says what is wrong, not merely that something is.
        rds = healthy_cluster(readers=("orders-2", "orders-3"))
        pre = _snapshot(handler_module, rds)
        rds.status = "modifying"
        rds.reader_endpoint = None

        result = self._verify(handler_module, rds, pre)

        assert len(result["issues"]) >= 3


class TestDispatch:
    def test_every_advertised_action_is_dispatchable(self, handler_module):
        assert set(handler_module.ACTIONS) == {
            "describe",
            "failover",
            "poll",
            "verify",
            "report",
        }

    def test_an_unknown_action_raises_and_lists_the_valid_ones(self, handler_module):
        with pytest.raises(ValueError, match="Unknown action"):
            handler_module.handler({"action": "reboot", "cluster_identifier": "orders"})

    def test_a_missing_action_raises(self, handler_module):
        with pytest.raises(ValueError, match="Unknown action"):
            handler_module.handler({"cluster_identifier": "orders"})

    def test_an_empty_event_raises_rather_than_defaulting(self, handler_module):
        with pytest.raises(ValueError, match="Unknown action"):
            handler_module.handler(None)

    def test_dispatch_routes_to_the_named_action(self, handler_module):
        install(
            handler_module,
            rds=healthy_cluster(),
            cloudwatch=RecordingCloudWatch(),
            sns=RecordingSNS(),
        )

        result = handler_module.handler(
            {"action": "describe", "cluster_identifier": "orders"}
        )

        assert result["writer"] == "orders-1"
