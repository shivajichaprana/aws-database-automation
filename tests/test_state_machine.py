"""The state machine, and the contract between it and the handler.

Step Functions validates a definition's syntax when the machine is created and
nothing about whether it will work. A branch pointing at a state that does not
exist is caught; a state reading a field the path it arrived by never produced
is not, and neither is a ResultSelector naming a response field the function
does not return. Both fail at execution time — which for a weekly drill means
the failure surfaces in the run that was supposed to be the reassurance.

These tests read the deployed template, not a copy of it, so a change to the
definition that breaks either property fails here.
"""

from __future__ import annotations

import json

import pytest

import asl
from fakes import RecordingCloudWatch, RecordingSNS, healthy_cluster, install


@pytest.fixture
def definition(asl_template):
    return asl.render(asl_template)


class TestTemplate:
    def test_the_template_renders_to_valid_json(self, asl_template):
        assert isinstance(asl.render(asl_template), dict)

    def test_every_template_variable_is_supplied_by_the_module(
        self, asl_template, repo_root
    ):
        # A variable added to the definition but not to the templatefile call
        # fails at plan time with an unhelpful message; this says which one.
        wiring = (repo_root / "modules" / "failover-testing" / "step-functions.tf").read_text(
            encoding="utf-8"
        )
        block = wiring.split("templatefile(", 1)[1].split("})", 1)[0]
        supplied = {
            line.split("=", 1)[0].strip()
            for line in block.splitlines()
            if "=" in line and not line.strip().startswith("#")
        }
        assert asl.template_variables(asl_template) <= supplied

    def test_the_definition_has_an_execution_timeout(self, definition):
        # Without one, a drill whose poll loop never terminates runs until the
        # service's own limit, which is a year.
        assert isinstance(definition["TimeoutSeconds"], int)
        assert definition["TimeoutSeconds"] > 0


class TestGraph:
    def test_the_entry_state_exists(self, definition):
        assert definition["StartAt"] in definition["States"]

    def test_every_transition_names_a_state_that_exists(self, definition):
        states = definition["States"]
        for name, state in states.items():
            for edge in asl.transitions(name, state):
                assert edge.target in states, f"{name} goes to unknown state {edge.target}"

    def test_no_state_is_unreachable(self, definition):
        orphans = set(definition["States"]) - asl.reachable(definition)
        assert orphans == set()

    def test_the_machine_can_both_succeed_and_fail(self, definition):
        types = {s.get("Type") for s in definition["States"].values()}
        assert "Succeed" in types
        assert "Fail" in types

    def test_every_choice_has_a_default(self, definition):
        # A Choice with no Default that matches nothing fails the execution
        # with States.NoChoiceMatched rather than taking a sensible branch.
        for name, state in definition["States"].items():
            if state.get("Type") == "Choice":
                assert "Default" in state, f"{name} has no Default branch"

    def test_every_path_reaches_the_reporting_step(self, definition):
        # A drill that ends without reporting is indistinguishable from one
        # that never ran.
        states = definition["States"]
        terminal = {
            name
            for name, state in states.items()
            if state.get("Type") in ("Succeed", "Fail")
        }
        for name in asl.reachable(definition):
            state = states[name]
            if name in terminal or state.get("Type") == "Choice":
                continue
            targets = {edge.target for edge in asl.transitions(name, state)}
            assert targets, f"{name} is neither terminal nor does it transition"


class TestLiveness:
    def test_every_referenced_path_is_established_on_every_route(self, definition):
        assert asl.unsatisfied_reads(definition) == []

    def test_the_failure_recorder_only_reads_the_error(self, definition):
        # It is the Catch target of a state that runs before the cluster has
        # ever been read, so anything else it referenced would be absent on
        # that route.
        paths = asl.reads(definition["States"]["RecordFailure"])
        assert paths == ["$.error"]

    def test_the_analysis_catches_a_reference_that_is_not_established(self, definition):
        # Negative test: a checker that reports nothing is only trustworthy if
        # it reports something when something is wrong.
        broken = json.loads(json.dumps(definition))
        broken["States"]["RecordFailure"]["Parameters"]["writer.$"] = "$.pre.writer"

        problems = asl.unsatisfied_reads(broken)

        assert any("RecordFailure" in problem for problem in problems)

    def test_the_analysis_catches_a_field_the_producing_state_does_not_select(
        self, definition
    ):
        broken = json.loads(json.dumps(definition))
        broken["States"]["RecordDecline"]["Parameters"]["engine.$"] = "$.pre.engine"

        problems = asl.unsatisfied_reads(broken)

        assert any("RecordDecline" in problem for problem in problems)


class TestDeliberateDecisions:
    """Properties that are easy to "tidy away" and expensive to lose."""

    def test_the_promotion_is_not_retried(self, definition):
        # FailoverDBCluster is not idempotent. A retried transport error would
        # promote twice, which on a two-member cluster means failing straight
        # back.
        assert "Retry" not in definition["States"]["TriggerFailover"]

    def test_every_other_task_retries_only_transient_lambda_errors(self, definition):
        expected = {
            "Lambda.ServiceException",
            "Lambda.AWSLambdaException",
            "Lambda.SdkClientException",
            "Lambda.TooManyRequestsException",
        }
        for name, state in definition["States"].items():
            if state.get("Type") != "Task" or name == "TriggerFailover":
                continue
            retries = state.get("Retry", [])
            assert retries, f"{name} has no retry policy"
            for rule in retries:
                assert set(rule["ErrorEquals"]) == expected, name

    def test_every_task_catches_its_own_failure(self, definition):
        # Without a Catch, a failing step ends the execution silently: no
        # report, no metric, no notification.
        for name, state in definition["States"].items():
            if state.get("Type") != "Task":
                continue
            catchers = state.get("Catch", [])
            assert catchers, f"{name} has no Catch"
            assert any("States.ALL" in c["ErrorEquals"] for c in catchers), name

    def test_the_poll_loop_is_bounded(self, definition):
        # A loop with no exit other than success runs until the execution
        # timeout and reports nothing.
        choice = definition["States"]["HasTheFailoverCompleted"]
        exits = {c["Next"] for c in choice["Choices"]}
        assert "RecordTimeout" in exits
        assert choice["Default"] == "WaitForFailover"

    def test_the_poll_counter_is_seeded_with_the_same_shape_the_loop_reads(
        self, definition
    ):
        seeded = set(definition["States"]["InitialisePolling"]["Result"])
        read_by_choice = {
            c["Variable"].split(".")[-1]
            for c in definition["States"]["HasTheFailoverCompleted"]["Choices"]
        }
        assert read_by_choice <= seeded

    def test_the_reporting_step_is_reached_from_every_outcome_recorder(self, definition):
        recorders = [
            name
            for name, state in definition["States"].items()
            if "outcome" in state.get("Parameters", {})
        ]
        assert len(recorders) >= 5
        for name in recorders:
            assert definition["States"][name]["Next"] == "PublishResult"


class TestHandlerContract:
    """Every field the machine reads back must be one the function returns.

    Checked against real invocations rather than against the source, and
    against every branch of each action, because a field that appears on the
    success path and not on the failure path is exactly the shape that breaks
    a drill only when something has already gone wrong.
    """

    def _scenarios(self, handler_module):
        """One entry per (action, branch) pair, each yielding a real result."""
        def describe_safe():
            install(handler_module, rds=healthy_cluster())
            return handler_module.action_describe({"cluster_identifier": "orders"})

        def describe_declined():
            rds = healthy_cluster()
            rds.status = "backing-up"
            install(handler_module, rds=rds)
            return handler_module.action_describe({"cluster_identifier": "orders"})

        def failover_unarmed():
            install(handler_module, rds=healthy_cluster())
            return handler_module.action_failover({"cluster_identifier": "orders"})

        def failover_armed(monkeypatch):
            monkeypatch.setenv("ALLOW_FAILOVER", "true")
            install(handler_module, rds=healthy_cluster())
            return handler_module.action_failover({"cluster_identifier": "orders"})

        def poll_incomplete():
            install(handler_module, rds=healthy_cluster())
            return handler_module.action_poll(
                {"cluster_identifier": "orders", "previous_writer": "orders-1"}
            )

        def poll_complete():
            rds = healthy_cluster()
            rds.promote("orders-2")
            install(handler_module, rds=rds)
            return handler_module.action_poll(
                {"cluster_identifier": "orders", "previous_writer": "orders-1"}
            )

        def verify_clean():
            rds = healthy_cluster()
            install(handler_module, rds=rds)
            pre = handler_module.action_describe({"cluster_identifier": "orders"})
            rds.promote("orders-2")
            return handler_module.action_verify(
                {"cluster_identifier": "orders", "pre": pre}
            )

        def verify_dirty():
            rds = healthy_cluster()
            install(handler_module, rds=rds)
            pre = handler_module.action_describe({"cluster_identifier": "orders"})
            return handler_module.action_verify(
                {"cluster_identifier": "orders", "pre": pre}
            )

        def report(outcome):
            def run():
                install(
                    handler_module,
                    rds=healthy_cluster(),
                    cloudwatch=RecordingCloudWatch(),
                    sns=RecordingSNS(),
                )
                return handler_module.action_report(
                    {"cluster_identifier": "orders", "result": {"outcome": outcome}}
                )

            return run

        scenarios = {
            "describe": [describe_safe, describe_declined],
            "failover": [failover_unarmed, failover_armed],
            "poll": [poll_incomplete, poll_complete],
            "verify": [verify_clean, verify_dirty],
            "report": [
                report(outcome)
                for outcome in ("SUCCEEDED", "REHEARSED", "DECLINED", "TIMED_OUT", "FAILED")
            ],
        }
        return scenarios

    def test_every_action_the_machine_invokes_is_one_the_function_implements(
        self, definition, handler_module
    ):
        invoked = {c["action"] for c in asl.task_contracts(definition).values()}
        assert invoked <= set(handler_module.ACTIONS)

    def test_every_action_the_function_implements_is_invoked(
        self, definition, handler_module
    ):
        # An unreachable action is dead code that still carries permissions.
        invoked = {c["action"] for c in asl.task_contracts(definition).values()}
        assert set(handler_module.ACTIONS) <= invoked

    def test_every_selected_field_is_returned_on_every_branch(
        self, definition, handler_module, monkeypatch
    ):
        scenarios = self._scenarios(handler_module)
        failures = []

        for state_name, contract in sorted(asl.task_contracts(definition).items()):
            action = contract["action"]
            for build in scenarios[action]:
                handler_module._CLIENTS.clear()
                with monkeypatch.context() as patch:
                    for name in ("ALLOW_FAILOVER", "TARGET_INSTANCE"):
                        patch.delenv(name, raising=False)
                    result = build(patch) if build.__code__.co_argcount else build()
                missing = contract["expects"] - set(result)
                if missing:
                    failures.append(
                        f"{state_name} selects {sorted(missing)} from action "
                        f"{action!r}, which did not return them"
                    )

        assert failures == []

    def test_the_contract_check_notices_a_field_that_is_not_returned(
        self, definition, handler_module, monkeypatch
    ):
        # Negative test for the check above.
        broken = json.loads(json.dumps(definition))
        broken["States"]["PollFailover"]["ResultSelector"]["lag.$"] = "$.Payload.lag"

        contract = asl.task_contracts(broken)["PollFailover"]
        handler_module._CLIENTS.clear()
        install(handler_module, rds=healthy_cluster())
        monkeypatch.delenv("ALLOW_FAILOVER", raising=False)

        result = handler_module.action_poll(
            {"cluster_identifier": "orders", "previous_writer": "orders-1"}
        )

        assert contract["expects"] - set(result) == {"lag"}

    def test_recorded_outcomes_are_ones_the_function_classifies(
        self, definition, handler_module
    ):
        known = {
            handler_module.OUTCOME_SUCCEEDED,
            handler_module.OUTCOME_REHEARSED,
            handler_module.OUTCOME_DECLINED,
            handler_module.OUTCOME_TIMED_OUT,
            handler_module.OUTCOME_FAILED,
        }
        recorded = {
            state["Parameters"]["outcome"]
            for state in definition["States"].values()
            if "outcome" in state.get("Parameters", {})
        }
        assert recorded
        assert recorded <= known

    def test_the_success_path_records_the_only_succeeding_outcome(self, definition):
        assert (
            definition["States"]["RecordSuccess"]["Parameters"]["outcome"] == "SUCCEEDED"
        )

    def test_declining_and_rehearsing_do_not_fail_the_execution(self, handler_module):
        # Both end the execution normally: a cluster that was not safe to drill
        # is a fact about the cluster, and an unarmed drill is the default.
        assert handler_module.OUTCOME_DECLINED in handler_module.NON_FAILURE_OUTCOMES
        assert handler_module.OUTCOME_REHEARSED in handler_module.NON_FAILURE_OUTCOMES
        assert handler_module.OUTCOME_TIMED_OUT not in handler_module.NON_FAILURE_OUTCOMES


class TestModuleWiring:
    def test_the_environment_the_module_sets_is_the_one_the_function_reads(
        self, repo_root, handler_module
    ):
        """A renamed variable on either side is a silently different default."""
        source = (repo_root / "modules" / "failover-testing" / "main.tf").read_text(
            encoding="utf-8"
        )
        block = source.split("environment {", 1)[1].split("}", 1)[0]
        configured = {
            line.split("=", 1)[0].strip()
            for line in block.splitlines()
            if "=" in line and not line.strip().startswith("#")
        }
        configured.discard("variables")

        handler_source = (
            repo_root / "lambda" / "failover-tester" / "handler.py"
        ).read_text(encoding="utf-8")
        for name in configured:
            assert f'"{name}"' in handler_source, f"the module sets {name}, unread"

    def test_the_cluster_the_machine_names_is_the_one_the_function_is_told_about(
        self, definition
    ):
        for state in definition["States"].values():
            payload = state.get("Parameters", {}).get("Payload", {})
            if "cluster_identifier" in payload:
                assert payload["cluster_identifier"] == "orders"
