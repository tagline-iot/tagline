# Implementation slice: wf-runs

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

Start and run workflows: run storage in the tenant database, the `workflow:` outbox destination, one transition per transaction, `task`, `pass`, `succeed` and `fail`, and the runs API.

## Requirement IDs

ADR-0016 Runs and Execution, slice 2

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0016 Runs and Execution | [ADR-0016 Runs and Execution](../../../adr/0016-workflows-declared-state-machines-over-functions.md#runs) | `src/app/workflows/` (runs, transitions), the tenant schema in `src/app/functions/service.zig`, the relay route, the pool invocation with `context.workflow`, handlers and routes. | A run through tasks and a `pass` to `succeed`, with input, `inputPath`, `resultPath` and `outputPath`; a failing task fails the run with its error; a duplicate delivery of a step does nothing; a restart in the middle of a run resumes it; the definition version is pinned; the run is one trace with `trigger: workflow` records; the runs API (start, idempotent start by `runId`, read, list). | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `workflow_runs` and `workflow_history`, the transition handler on a relay-thread store, task invocations on the pool, the runs API.

### Excluded

- `retry`, `catch`, `choice`, `wait` (wf-control-flow); `parallel` (wf-parallel).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Not run yet. |
| Documentation | always | `dokku check --format json` | Not run yet. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `wf-definitions`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Large: the execution core.
