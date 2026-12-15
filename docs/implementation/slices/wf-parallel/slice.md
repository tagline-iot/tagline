# Implementation slice: wf-parallel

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

Parallel branches as child runs, joined into one result.

## Requirement IDs

ADR-0016 Execution, slice 4

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0016 Execution | [ADR-0016 Execution](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution) | `src/app/workflows/` (child runs, the join), tests beside it. | Branches run as child runs; the last to end queues the parent's next step with the outputs in branch order, exactly once even when branches end at the same time; a failed branch cancels the others and fails the state, which `retry` and `catch` handle; nesting up to the depth limit. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- Child runs and the join counter in the parent run.

### Excluded

- A `map` state.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: functions suite green; `make tagline-host-ci` exit 0; the two end-to-end tests passed 4 forced reruns. Storage: fork once (a repeat is stale), branch runs with parent, branch and path; the join queued once, by the last branch, with outputs in branch order; a failed branch stopping the wait and cancelling siblings and a nested branch; a cancelled branch's end changing nothing; the columns added to a wf-runs database. Engine: fork input, the join's result, branch paths and their lookup. Through the relay and pool: two branches, one with a nested `parallel`, joined across a restart, sharing the trace, not listed; a failing branch cancelling a slow one, caught to a fallback, and failing the run when uncaught. Live on a scratch server with a tenant database from earlier slices: a `parallel` of a task and a 1 s wait joined into `[{total:30}, {carrier:dhl}]`. |
| Documentation | always | `dokku check --format json` | Passed: 465 issues, the baseline. ADR-0016 Execution records `parallel` as built. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `wf-control-flow`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Medium.
