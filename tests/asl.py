"""A small reader for the drill's state machine definition.

The definition ships as a Terraform template, so it is not valid JSON until the
template variables are substituted. Rendering it here with placeholder values
lets the tests analyse exactly the document that gets deployed, rather than a
second copy that can drift away from it.

Two analyses are built on top of the parsed document:

  reachability   every transition names a state that exists, and every state is
                 reachable from the entry point

  liveness       every ``$.something`` a state reads has been established on
                 EVERY path that can reach that state

The second one matters because Step Functions does not check it. A state that
reads a field the path it arrived by never produced fails at execution time,
which for a weekly drill means a failure discovered a week later, in the run
that was supposed to be the reassurance.
"""

from __future__ import annotations

import json
import re
from typing import Any, Dict, Iterable, List, NamedTuple, Optional, Set, Tuple

# Values used to render the template. The account id is the documented
# placeholder; nothing here is read against a real account.
TEMPLATE_VALUES: Dict[str, Any] = {
    "partition": "aws",
    "function_arn": "arn:aws:lambda:us-east-1:123456789012:function:orders-failover-drill",
    "cluster_identifier": "orders",
    "poll_interval_seconds": 15,
    "max_poll_attempts": 40,
    "state_machine_timeout_seconds": 1800,
}

_TOKEN = re.compile(r"\$\{([a-z_][a-z0-9_]*)\}")

# A root that is produced with an unknown field set: any field read from it is
# accepted. Used for the error object, whose shape the service decides.
ANY_FIELDS = frozenset({"*"})


def template_variables(template: str) -> Set[str]:
    return set(_TOKEN.findall(template))


def render(template: str, values: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """Substitute the template variables and parse the result as JSON."""
    values = {**TEMPLATE_VALUES, **(values or {})}
    missing = template_variables(template) - set(values)
    if missing:
        raise AssertionError(f"no test value for template variable(s): {sorted(missing)}")

    def substitute(match: "re.Match[str]") -> str:
        return str(values[match.group(1)])

    return json.loads(_TOKEN.sub(substitute, template))


# ---------------------------------------------------------------------------
# Structure
# ---------------------------------------------------------------------------


def _root_of(result_path: Optional[str]) -> Optional[str]:
    """`$.pre` -> `pre`. A null or `$` ResultPath produces no new root."""
    if not result_path or result_path == "$":
        return None
    if not result_path.startswith("$."):
        raise AssertionError(f"unsupported ResultPath: {result_path!r}")
    return result_path[2:].split(".")[0]


def produced(state: Dict[str, Any]) -> Tuple[Optional[str], frozenset]:
    """The root a state writes, and the fields it puts there."""
    root = _root_of(state.get("ResultPath"))
    if root is None:
        return None, frozenset()

    if "ResultSelector" in state:
        source: Dict[str, Any] = state["ResultSelector"]
    elif "Parameters" in state and state.get("Type") == "Pass":
        source = state["Parameters"]
    elif "Result" in state and isinstance(state.get("Result"), dict):
        source = state["Result"]
    else:
        return root, ANY_FIELDS

    return root, frozenset(key[:-2] if key.endswith(".$") else key for key in source)


def _payload_reads(payload: Any) -> Iterable[str]:
    if isinstance(payload, dict):
        for key, value in payload.items():
            if key.endswith(".$") and isinstance(value, str) and value.startswith("$."):
                yield value
            else:
                yield from _payload_reads(value)
    elif isinstance(payload, list):
        for item in payload:
            yield from _payload_reads(item)


def reads(state: Dict[str, Any]) -> List[str]:
    """Every `$.x[.y]` reference a state evaluates against its input."""
    found: List[str] = []
    if state.get("Type") == "Choice":
        for choice in state.get("Choices", []):
            variable = choice.get("Variable")
            if isinstance(variable, str) and variable.startswith("$."):
                found.append(variable)
    for section in ("Parameters", "Result"):
        if section in state:
            found.extend(_payload_reads(state[section]))
    return found


class Edge(NamedTuple):
    """One outgoing transition.

    ``adds`` is the root the edge itself establishes, and ``via_catch`` records
    whether the edge is an error path. The distinction is load-bearing: a state
    reached through a Catch was reached BECAUSE the source state failed, so the
    source's own ResultPath was never written. Treating a Catch edge like an
    ordinary one would credit the failed state with output it never produced.
    """

    target: str
    adds: Optional[str]
    via_catch: bool


def transitions(name: str, state: Dict[str, Any]) -> List[Edge]:
    """Every outgoing edge, including the error paths."""
    edges: List[Edge] = []
    if "Next" in state:
        edges.append(Edge(state["Next"], None, False))
    if state.get("Type") == "Choice":
        for choice in state.get("Choices", []):
            if "Next" in choice:
                edges.append(Edge(choice["Next"], None, False))
        if "Default" in state:
            edges.append(Edge(state["Default"], None, False))
    for catcher in state.get("Catch", []):
        if "Next" in catcher:
            edges.append(
                Edge(catcher["Next"], _root_of(catcher.get("ResultPath")), True)
            )
    return edges


def reachable(definition: Dict[str, Any]) -> Set[str]:
    states = definition["States"]
    seen: Set[str] = set()
    queue = [definition["StartAt"]]
    while queue:
        name = queue.pop()
        if name in seen or name not in states:
            continue
        seen.add(name)
        queue.extend(edge.target for edge in transitions(name, states[name]))
    return seen


# ---------------------------------------------------------------------------
# Liveness
# ---------------------------------------------------------------------------

Environment = Dict[str, frozenset]


def _meet(left: Optional[Environment], right: Environment) -> Environment:
    """Keep only what holds on both incoming paths."""
    if left is None:
        return dict(right)
    merged: Environment = {}
    for root, fields in left.items():
        if root not in right:
            continue
        other = right[root]
        if fields is ANY_FIELDS or other is ANY_FIELDS:
            merged[root] = ANY_FIELDS
        else:
            merged[root] = fields & other
    return merged


def solve_liveness(definition: Dict[str, Any]) -> Dict[str, Environment]:
    """What is guaranteed to exist on entry to each state.

    A least fixed point over the meet of every incoming edge. The entry state
    starts empty because a scheduled execution is started with an input the
    machine itself does not control.
    """
    states = definition["States"]
    live = reachable(definition)
    entry: Dict[str, Optional[Environment]] = {definition["StartAt"]: {}}

    for _ in range(len(states) + 2):
        changed = False
        pending: Dict[str, Optional[Environment]] = {definition["StartAt"]: {}}

        for name in live:
            current = entry.get(name)
            if current is None:
                continue
            root, fields = produced(states[name])
            succeeded = dict(current)
            if root is not None:
                succeeded[root] = fields

            for edge in transitions(name, states[name]):
                if edge.target not in live:
                    continue
                # An error path carries what was true on ENTRY to the failed
                # state, plus the error, and nothing that state would have
                # produced had it completed.
                contribution = dict(current) if edge.via_catch else dict(succeeded)
                if edge.adds is not None:
                    contribution[edge.adds] = ANY_FIELDS
                pending[edge.target] = _meet(pending.get(edge.target), contribution)

        for name, value in pending.items():
            if entry.get(name) != value:
                changed = True
            entry[name] = value

        if not changed:
            break

    return {name: value for name, value in entry.items() if value is not None}


def unsatisfied_reads(definition: Dict[str, Any]) -> List[str]:
    """Every read a state makes that its incoming paths do not guarantee."""
    states = definition["States"]
    environments = solve_liveness(definition)
    problems: List[str] = []

    for name in sorted(reachable(definition)):
        available = environments.get(name, {})
        for path in reads(states[name]):
            parts = path[2:].split(".")
            root = parts[0]
            if root not in available:
                problems.append(f"{name} reads {path} but {root!r} is not established")
                continue
            fields = available[root]
            if fields is ANY_FIELDS or len(parts) == 1:
                continue
            if parts[1] not in fields:
                problems.append(
                    f"{name} reads {path} but {root!r} carries {sorted(fields)}"
                )
    return problems


# ---------------------------------------------------------------------------
# The handler contract
# ---------------------------------------------------------------------------


def task_contracts(definition: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    """For each Lambda task: the action it invokes and the fields it reads back."""
    contracts: Dict[str, Dict[str, Any]] = {}
    for name, state in definition["States"].items():
        if state.get("Type") != "Task":
            continue
        payload = state.get("Parameters", {}).get("Payload", {})
        action = payload.get("action")
        if action is None:
            continue
        selector = state.get("ResultSelector", {})
        expected = set()
        for key, value in selector.items():
            if key.endswith(".$") and isinstance(value, str):
                if not value.startswith("$.Payload."):
                    raise AssertionError(
                        f"{name} selects {value!r}, which is not a field of the response"
                    )
                expected.add(value[len("$.Payload."):])
        contracts[name] = {"action": action, "expects": expected}
    return contracts
