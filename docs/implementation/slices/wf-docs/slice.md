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
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: no runtime code changed; functions suite green; `make tagline-host-ci` exit 0; shellcheck clean. On a scratch server, `deploy.sh order-flow` deployed four task functions with no trigger (a POST to one answers 404), the workflow and the HTTP entry, and `order-flow-smoke.sh` passed three times, the second after deploying again and the third after a cleanup of the script: an order confirmed through six states and stored; the same order again starting nothing new; a busy warehouse retried once, then confirmed; an out-of-stock order caught to review with the error kept; an order over 1000 routed to review without a reservation; a malformed order failing the run with `invalid-order`; an orderId that cannot name a run refused with 400. |
| Documentation | always | `dokku check --format json` | Passed: 465 issues, the baseline. New reference page `docs/reference/workflows.md`; a workflow section in the functions testing guide (later sections renumbered, two links to them updated); ADR-0016 links both. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `wf-functions`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Small to medium.
