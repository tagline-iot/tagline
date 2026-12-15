# Implementation slice: wf-functions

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

Workflows from functions and for operators: `tagline:workflow`, grants, cancel, the CLI and retention of ended runs.

## Requirement IDs

ADR-0016 Runs and Observability, slice 5

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0016 Runs and Observability | [ADR-0016 Runs and Observability](../../../adr/0016-workflows-declared-state-machines-over-functions.md#runs) | `functions/src/runtime.zig` and the hosts (`tagline:workflow`), `functions/src/manifest.zig` (the `workflows` grant), `functions/src/cli.zig` (`tagline-fn workflow ...`), run retention in the tenant runtime. | `start` from a function, inside a transaction (the run exists only if it commits) and outside; the grant; cancel at the next transition; `tagline-fn workflow deploy | start | runs | run`; ended runs pruned after retention. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- The module, the grant, cancel, the CLI and retention.

### Excluded

- Documentation (wf-docs).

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
- Starts after: `wf-parallel`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Medium.
