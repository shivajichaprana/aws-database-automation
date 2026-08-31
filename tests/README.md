# Failover drill tests

An offline suite for the failover drill: the Lambda that performs each step and
the state machine that sequences them. Nothing here reaches AWS, nothing is
created, and no credentials are needed.

```bash
pip install -r tests/requirements.txt
pytest tests -q
```

## Why these tests exist

Terraform checks that the configuration is well-formed. Step Functions checks
that the state machine's syntax is valid when the machine is created. Neither
of them checks the two things most likely to be wrong here:

- **What the function returns.** A `ResultSelector` naming a response field the
  function does not produce is accepted at creation and fails at execution.
- **What the machine reads.** A state referencing a path that the route it
  arrived by never established is likewise accepted, and likewise fails at
  execution.

For a drill that runs on a schedule, an execution-time failure surfaces in the
run that was supposed to be the reassurance.

## What is enforced

| Area | Checks |
| --- | --- |
| Environment helpers | Empty and whitespace values read as unset, unparseable integers fall back rather than raise, timestamps round-trip and degrade to unknown rather than to zero |
| Reading the cluster | Writer identification, readers ordered by promotion tier with untiered members last, member health drawn from the instance description, paginated pages all read, an unreadable instance description degrades instead of failing the drill |
| Safety | Every decline path — too few members, a cluster that is not available, an unhealthy member, no writer — and the two that must **not** decline: unknown member health, and a raised minimum |
| Promotion | An unarmed drill never calls the mutating API; an armed one does; targets are resolved even when unarmed, and a target that is not a member or is already the writer is refused |
| Polling | Completion requires all three conditions, the attempt budget advances and never goes negative, elapsed time is measured from the request |
| Verification | A lost member, a former writer that never rejoins or rejoins unhealthy, an unpublished reader endpoint, and several problems reported together |
| Reporting | Per-outcome metrics, recovery time published only for a real recovery, the cluster dimension on every metric, a lost metric not losing the notification, the subject inside the service limit |
| State machine | Reachability, every transition resolving, every Choice having a default, every task catching its own failure, the poll loop bounded, and the promotion carrying no retry |
| Liveness | A fixed point proving every `$.x` a state reads is established on **every** route that reaches it |
| Contract | Every field a `ResultSelector` names is returned by that action on **every** branch, checked against real invocations |
| Wiring | The environment the module sets is the environment the function reads, and every template variable the definition uses is supplied |

## How the suite is trusted

A passing suite is only evidence if it can fail. This one is checked by
injecting deliberate defects into a throwaway copy and confirming each is
caught — an unarmed drill that promotes anyway, a poll that ignores whether the
writer changed, a timed-out drill counted as a pass, a retry added to the
promotion, a selector naming a field the function does not return, a state
reading a path its route never established, and a renamed environment variable.

## Known limitations

- **The state machine is analysed, not executed.** Reachability, liveness and
  the response contract are checked statically; the service's own evaluation of
  a Choice comparison is not.
- **The Terraform wiring is read with regular expressions**, not parsed. The
  two checks that do this — the environment block and the template variables —
  are narrow on purpose and will report a missing match rather than guess.
- **Recovery timing is not simulated.** The measurements are asserted for
  shape, presence and units; how long a real promotion takes is a property of
  the cluster.
