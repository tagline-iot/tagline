# Implementation slice: dbg-engine-hooks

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
- [Remaining limitations](#remaining-limitations)
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Carry quickjs-ng PR #1421 as patches on v0.18.0 and expose its trace, stack, variable and frame-eval API to Zig.

## Requirement IDs

ADR-0013 Engine hooks, slice 1

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0013 Engine hooks | [ADR-0013 Engine hooks](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#engine-hooks); `quickjs/tools/patch_quickjs.zig`; `quickjs/build.zig`; PR #1421 diff; `quickjs/src/root.zig`. | See the source of truth. | quickjs package tests: the trace callback fires at each statement with line and column only for code parsed with a handler; `debugger;` sets its flag; non-zero aborts with "aborted by debugger"; stack depth, locals with closures, setting a variable and rejecting a `const`, eval in a frame. functions tests still pass with no handler. | `cd quickjs && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- The patch tool patches `quickjs.h` and `quickjs-opcode.h` as well as `quickjs.c`.
- PR #1421 ported onto v0.18.0 as exact-match patches; `BC_VERSION` bump included.
- Zig bindings and tests in `quickjs/src`.

### Excluded

- Any debugger protocol (slice 2).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd quickjs && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Not run. |
| Documentation | always | `dokku check --format json` | Not run. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- None recorded yet.

## Slice sizing

Medium: the port must be checked hunk by hunk against v0.18.0.
