"""Publishing the result.

A drill nobody hears about is a drill that did not happen, so the reporting
step has two jobs that fail differently: the metrics feed the alarms, and the
notification feeds a person. Losing the first must not lose the second.
"""

from __future__ import annotations

import pytest

from fakes import RecordingCloudWatch, RecordingSNS, healthy_cluster, install


def _report(handler_module, result, *, cloudwatch=None, sns=None):
    cloudwatch = cloudwatch if cloudwatch is not None else RecordingCloudWatch()
    sns = sns if sns is not None else RecordingSNS()
    install(handler_module, rds=healthy_cluster(), cloudwatch=cloudwatch, sns=sns)
    published = handler_module.action_report(
        {"cluster_identifier": "orders", "result": result}
    )
    return published, cloudwatch, sns


class TestMetrics:
    def test_every_outcome_publishes_that_a_drill_ran(self, handler_module):
        # "Did the mechanism run" and "did the failover work" are different
        # questions, and a declined drill answers the first one yes.
        for outcome in ("SUCCEEDED", "REHEARSED", "DECLINED", "TIMED_OUT", "FAILED"):
            _, cloudwatch, _ = _report(handler_module, {"outcome": outcome})
            assert cloudwatch.metrics["DrillsRun"] == 1.0

    @pytest.mark.parametrize(
        "outcome,succeeded,failed,declined",
        [
            ("SUCCEEDED", 1.0, 0.0, 0.0),
            ("REHEARSED", 0.0, 0.0, 0.0),
            ("DECLINED", 0.0, 0.0, 1.0),
            ("TIMED_OUT", 0.0, 1.0, 0.0),
            ("FAILED", 0.0, 1.0, 0.0),
        ],
    )
    def test_outcome_metrics(self, handler_module, outcome, succeeded, failed, declined):
        _, cloudwatch, _ = _report(handler_module, {"outcome": outcome})

        assert cloudwatch.metrics["DrillSucceeded"] == succeeded
        assert cloudwatch.metrics["DrillFailed"] == failed
        assert cloudwatch.metrics["DrillDeclined"] == declined

    def test_a_rehearsal_is_not_counted_as_a_failure(self, handler_module):
        # An unarmed drill is the shipped default. Counting it as a failure
        # would alarm on every run of a correctly configured deployment.
        _, cloudwatch, _ = _report(handler_module, {"outcome": "REHEARSED"})
        assert cloudwatch.metrics["DrillFailed"] == 0.0

    def test_recovery_time_is_published_only_for_a_real_recovery(self, handler_module):
        _, cloudwatch, _ = _report(
            handler_module, {"outcome": "SUCCEEDED", "failover_seconds": 41.5}
        )
        assert cloudwatch.metrics["FailoverSeconds"] == 41.5

        # A timed-out drill has an elapsed time, but publishing it would put a
        # number that is really "the budget" into a series meant to hold
        # recovery times.
        _, cloudwatch, _ = _report(
            handler_module, {"outcome": "TIMED_OUT", "failover_seconds": 600.0}
        )
        assert "FailoverSeconds" not in cloudwatch.metrics

    def test_a_success_without_a_measurement_omits_the_metric(self, handler_module):
        _, cloudwatch, _ = _report(handler_module, {"outcome": "SUCCEEDED"})
        assert "FailoverSeconds" not in cloudwatch.metrics

    def test_recovery_time_carries_the_seconds_unit(self, handler_module):
        _, cloudwatch, _ = _report(
            handler_module, {"outcome": "SUCCEEDED", "failover_seconds": 12.0}
        )
        data = cloudwatch.calls[0]["MetricData"]
        by_name = {d["MetricName"]: d for d in data}
        assert by_name["FailoverSeconds"]["Unit"] == "Seconds"
        assert by_name["DrillsRun"]["Unit"] == "Count"

    def test_every_metric_is_dimensioned_by_cluster(self, handler_module):
        # Without the dimension the series from two clusters would be summed
        # into one, and a failing drill would be hidden by a passing one.
        _, cloudwatch, _ = _report(handler_module, {"outcome": "SUCCEEDED"})
        for datum in cloudwatch.calls[0]["MetricData"]:
            assert datum["Dimensions"] == [
                {"Name": "ClusterIdentifier", "Value": "orders"}
            ]

    def test_the_namespace_is_configurable(self, handler_module, monkeypatch):
        monkeypatch.setenv("METRIC_NAMESPACE", "Custom/Drills")
        _, cloudwatch, _ = _report(handler_module, {"outcome": "SUCCEEDED"})
        assert cloudwatch.calls[0]["Namespace"] == "Custom/Drills"

    def test_a_failed_metric_publication_does_not_lose_the_report(self, handler_module):
        published, _, sns = _report(
            handler_module,
            {"outcome": "SUCCEEDED"},
            cloudwatch=RecordingCloudWatch(raises=True),
        )

        assert published["outcome"] == "SUCCEEDED"
        assert sns.calls == []  # no topic configured in this test

    def test_a_failed_metric_publication_still_notifies(self, handler_module, monkeypatch):
        monkeypatch.setenv("SNS_TOPIC_ARN", "arn:aws:sns:us-east-1:123456789012:drills")
        published, _, sns = _report(
            handler_module,
            {"outcome": "FAILED"},
            cloudwatch=RecordingCloudWatch(raises=True),
        )

        assert len(sns.calls) == 1
        assert published["succeeded"] is False


class TestNotification:
    def test_nothing_is_published_without_a_topic(self, handler_module):
        _, _, sns = _report(handler_module, {"outcome": "SUCCEEDED"})
        assert sns.calls == []

    def test_the_subject_names_the_outcome_and_the_cluster(
        self, handler_module, monkeypatch
    ):
        monkeypatch.setenv("SNS_TOPIC_ARN", "arn:aws:sns:us-east-1:123456789012:drills")

        _, _, sns = _report(handler_module, {"outcome": "DECLINED"})

        subject = sns.calls[0]["Subject"]
        assert "DECLINED" in subject
        assert "orders" in subject

    def test_the_subject_stays_within_the_service_limit(
        self, handler_module, monkeypatch
    ):
        # SNS rejects a subject longer than 100 characters, which would turn a
        # reportable failure into an unreportable one.
        monkeypatch.setenv("SNS_TOPIC_ARN", "arn:aws:sns:us-east-1:123456789012:drills")
        long_name = "orders-" + ("x" * 200)
        install(
            handler_module,
            rds=healthy_cluster(long_name),
            cloudwatch=RecordingCloudWatch(),
            sns=RecordingSNS(),
        )

        handler_module.action_report(
            {"cluster_identifier": long_name, "result": {"outcome": "FAILED"}}
        )

        sns = handler_module._CLIENTS["sns"]
        assert len(sns.calls[0]["Subject"]) <= 100


class TestSummary:
    def test_the_summary_reports_both_writers_and_the_measurement(self, handler_module):
        summary = handler_module._summary(
            "orders",
            {
                "outcome": "SUCCEEDED",
                "writer_before": "orders-1",
                "writer_after": "orders-2",
                "failover_seconds": 38.2,
            },
        )

        assert "orders-1" in summary
        assert "orders-2" in summary
        assert "38.2s" in summary

    def test_every_issue_is_listed(self, handler_module):
        summary = handler_module._summary(
            "orders",
            {"outcome": "FAILED", "issues": ["the reader endpoint is not published",
                                             "member(s) not available: orders-3"]},
        )

        assert "reader endpoint" in summary
        assert "orders-3" in summary

    def test_an_error_object_is_rendered_rather_than_dropped(self, handler_module):
        summary = handler_module._summary(
            "orders", {"outcome": "FAILED", "error": {"Error": "States.TaskFailed"}}
        )
        assert "States.TaskFailed" in summary

    def test_the_measurement_is_qualified_as_control_plane(self, handler_module):
        # The number is honest only if the report says what it does not include.
        summary = handler_module._summary("orders", {"outcome": "SUCCEEDED"})
        assert "control plane" in summary
        assert "connection-pool" in summary

    def test_a_declined_drill_states_the_reason(self, handler_module):
        summary = handler_module._summary(
            "orders", {"outcome": "DECLINED", "detail": "cluster has 1 member(s)"}
        )
        assert "1 member(s)" in summary


class TestOutcomeClassification:
    @pytest.mark.parametrize("outcome", ["SUCCEEDED", "REHEARSED", "DECLINED"])
    def test_non_failure_outcomes_end_the_execution_normally(
        self, handler_module, outcome
    ):
        published, _, _ = _report(handler_module, {"outcome": outcome})
        assert published["succeeded"] is True

    @pytest.mark.parametrize("outcome", ["FAILED", "TIMED_OUT"])
    def test_failure_outcomes_fail_the_execution(self, handler_module, outcome):
        published, _, _ = _report(handler_module, {"outcome": outcome})
        assert published["succeeded"] is False

    def test_a_result_with_no_outcome_is_treated_as_a_failure(self, handler_module):
        # Silence is not success. A result that lost its outcome somewhere in
        # the machine must not be reported as a passing drill.
        published, _, _ = _report(handler_module, {})
        assert published["outcome"] == "FAILED"
        assert published["succeeded"] is False

    def test_a_missing_result_is_treated_as_a_failure(self, handler_module):
        install(
            handler_module,
            rds=healthy_cluster(),
            cloudwatch=RecordingCloudWatch(),
            sns=RecordingSNS(),
        )

        published = handler_module.action_report({"cluster_identifier": "orders"})

        assert published["succeeded"] is False
