# Implementation slice: dbg-core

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

Port QuickJS-Debugger's session and CDP handler to Zig over a channel interface.

## Requirement IDs

ADR-0013 Debugger core in Zig, slice 2

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0013 Debugger core in Zig | [ADR-0013 Debugger core in Zig](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#debugger-core-in-zig); `functions/src/debug/`; G-Yong/QuickJS-Debugger `debugger/src/cdp/`. | See the source of truth. | In-process tests drive CDP JSON through a test channel against `runtime.invoke`: wait for `runIfWaitingForDebugger`, set a breakpoint by URL, pause with the right frames and scopes, read and set a variable, evaluate on a frame, step over/into/out, skip built-in modules when stepping, pause on `debugger;` and on exceptions, resume to the result. | `cd functions && zig build test`. |

## Scope

### Included

- CDP `Debugger` and `Runtime` methods listed in the ADR; other methods answer `{}`.
- A channel interface: send, blocking receive, non-blocking poll.
- `Request.debug` in the runtime: set the trace handler before the module is parsed.
- The MIT notice in the ported files and a `THIRD_PARTY_NOTICES` file.

### Excluded

- Server, sessions, sandbox relay (slices 3 and 4).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`. | Not run. |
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

Large: about 60 KB of C++ to port, with tests per CDP method.
