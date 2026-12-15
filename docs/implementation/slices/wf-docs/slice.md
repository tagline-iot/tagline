# Implementation slice: wf-docs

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

Document workflows for function authors and operators, convert the pipeline example to a workflow, and propose ADR-0016 for acceptance.

## Requirement IDs

ADR-0016 Consequences, slice 6

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0016 Consequences | [ADR-0016 Consequences](../../../adr/0016-workflows-declared-state-machines-over-functions.md#consequences) | `docs/reference/` (a workflows page), `functions/examples/` (the pipeline as a workflow, with a `choice`, a `retry` and a `catch`; its deploy case and smoke script), ADR-0016. | The example deploys and its smoke script passes against a running server. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- The language, the APIs, idempotent tasks, limits and errors.
- The example and its checks.

### Excluded

- New runtime behavior.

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
- Starts after: `wf-functions`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Small to medium.
