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
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: functions suite (133 tests) green; `make tagline-host-ci` exit 0; the new end-to-end tests passed 3 forced reruns. Runtime: `start` with a generated and a given run ID, in a committed transaction and one that throws (no event), the grant, a missing workflow, bad run IDs and input, and `unavailable` without a workflow source; the same through the process sandbox. Manifest: the `workflows` grant, its round trip and the `--workflow` flag. Storage: cancel of a run and its branch, of an ended run and of a branch run; a stale step after cancel; prune by age and batch, keeping branches of running parents; the start payload. Through the pool: a function starting runs in and out of a transaction on its own trace, a rollback starting nothing, a repeated run ID starting nothing new; a cancel during a wait, whose step then does nothing; a run pruned by the next start. HTTP: cancel, 409 `run_ended`, 404s. Live on a scratch server with the CLI: `workflow deploy`, `start --run-id`, `runs --status`, `cancel` (then 409), `run`, `list`; a function deployed with `--workflow order` started a run from a transaction that succeeded on the function's trace; without the grant, `start` threw. |
| Documentation | always | `dokku check --format json` | Passed: 465 issues, the baseline. ADR-0016 Execution records starts from functions, cancel, retention and the CLI as built. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `wf-parallel`.

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Medium.
