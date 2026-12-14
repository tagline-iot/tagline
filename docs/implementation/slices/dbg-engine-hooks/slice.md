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

- `quickjs/patches/debugger-api.diff`: the PR's diff, without its `api-test.c` part. All 21 hunks apply to v0.18.0 unchanged.
- `quickjs/tools/patch_quickjs.zig` applies unified diffs. A hunk's context and removed lines must occur exactly once in the file; line numbers are ignored. It writes patched `quickjs.c`, `quickjs.h` and `quickjs-opcode.h` to one directory, which comes first on every include path. The tool has a test.
- A text patch fixing `JS_EvalInStackFrame` so it sees every binding of the innermost scope. The PR started the scope chain at the first variable declared, and the chain runs backwards.
- `quickjs/src/debug.zig`: `setTraceHandler` with a `TraceHandler`, `stackDepth`, `localVariables`, `setVariable`, `evalInFrame` and `atomText`.

### Excluded

- Any debugger protocol (slice 2).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd quickjs && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: quickjs 29 tests, functions 98, host CI exit 0. Tests cover:<br>- statements traced only in code parsed with a handler, with function names and lines;<br>- `debugger;` flagged, and nothing traced after the handler is removed;<br>- arguments, locals and closures listed with their kinds, and the caller's frame read;<br>- `const` writes rejected, unknown names reported, and a write that changes the result;<br>- eval in a frame, including inside a nested block;<br>- abort throws `InternalError: aborted by debugger`;<br>- the patch tool applies hunks by text and rejects ambiguous or foreign hunks. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- Frame eval picks the deepest block scope of the function, not the block the frame is paused in. Paused after a block ends, it can still see that block's bindings, and with two sibling blocks it may see the wrong one.
- `debugger;` now always compiles to `OP_debugger_stmt`, which does nothing without a handler.
- The PR is not merged. Each engine upgrade must re-apply it.

## Slice sizing

Medium: the port must be checked hunk by hunk against v0.18.0.
