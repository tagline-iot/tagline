# Implementation slice: wf-control-flow

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Objective](#objective)
- [Requirement IDs](#requirement-ids)
- [Scope and source of truth](#scope-and-source-of-truth)
- [Scope](#scope)
- [Acceptance gates](#acceptance-gates)
- [State](#state)
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Retries and fallbacks for tasks, branching on data, and waiting.

## Requirement IDs

ADR-0016 Execution, slice 3

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0016 Execution | [ADR-0016 Execution](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution) | `src/app/workflows/` (retry, catch, choice, wait), tests beside it. | `retry` matching error codes and kinds with backoff as delayed steps; `catch` routing to a state with the error at `resultPath`; unmatched errors failing the run; `choice` with every comparison and `and`/`or`/`not`, `default`, and `no-choice`; `wait` by seconds and by `untilPath`, bounded; a wait survives a restart. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- The four behaviors, through the outbox's `available_at_ms`.

### Excluded

- `parallel`.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: functions suite green; `make tagline-host-ci` exit 0. Engine: every comparison, `and`/`or`/`not`, `default` and `no-choice`; `wait` by seconds and by `untilPath` (milliseconds, RFC 3339 with offsets and fractions, past times, bad dates, over 30 days), a `wait` that ends the run; `recover` with retries by code and by `"*"`, the first matching rule deciding, backoff growth and its cap, catch with `resultPath`, unmatched errors. Storage: a delayed step, the attempt, and a recovered failure recorded. Through the relay and pool: a task retried twice with 100 and 200 ms backoff, then succeeding, three invocations; an error caught to a fallback state with the error at `resultPath`; an unmatched error failing the run; a 1 s wait that survives a restart, then a choice routing two runs. Live on a scratch server (1 s relay scan): an order workflow with choice, a 2 s wait, a retry and a catch ran three runs to succeeded, caught and failed. |
| Documentation | always | `dokku check --format json` | Passed: 465 issues, the baseline. ADR-0016 Execution records the semantics as built. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `wf-runs`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Medium.
