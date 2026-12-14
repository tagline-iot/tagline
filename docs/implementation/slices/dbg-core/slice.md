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

- CDP `Debugger` and `Runtime` methods listed in the ADR, plus `Debugger.getPossibleBreakpoints`; other methods answer `{}`.
- A channel interface: send, blocking receive, non-blocking poll (`functions/src/debug/channel.zig`), with a scripted client for tests.
- The session (`functions/src/debug/session.zig`): breakpoints by URL or URL pattern, stepping, `debugger;`, `Debugger.pause`, pause on exceptions, frames with local, closure and global scopes, evaluation and variable writes in a frame.
- `Request.debug` in the runtime:
  - the trace handler is set before the module is parsed;
  - built-in modules are registered as scripts when they load;
  - the run waits for `Runtime.runIfWaitingForDebugger` before its time limits start;
  - while paused, the deadline and CPU budget stop, and evaluations get their own limits.
- Engine additions in `quickjs/patches/debugger-frames.diff`, with Zig bindings and a test: caller positions (`JS_GetStackFrameInfo`) and a callback before each throw.
- The MIT notice in the ported file and a `THIRD_PARTY_NOTICES` file.

### Excluded

- Server, sessions, sandbox relay (slices 3 and 4).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd quickjs && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: quickjs 16 Zig and 14 C API tests, functions 95 and 11 CLI tests, host CI exit 0. A scripted client drives `runtime.invoke` and checks:<br>- `scriptParsed`, `executionContextCreated`, breakpoints by `url` and `urlRegex` with their locations, script source;<br>- a pause with the callee's and caller's frames, lines and scopes; `getProperties` on a scope;<br>- evaluation in the paused frame and in its caller; a variable write that changes the result; `const` and unknown names refused;<br>- step into, over and out, in order; stepping through `tagline:http` stops only in the route handler, with the module's frames in the stack;<br>- `Debugger.pause` while running, `debugger;`, and pause on a caught and an uncaught throw with the thrown value;<br>- time spent waiting and paused is not counted, and an endless evaluation is stopped without failing the run;<br>- a client that leaves before the start cancels the run, and one that leaves while paused aborts it;<br>- unknown methods answer `{}`; bad requests answer an error.<br>The engine test checks that a throw is reported once, at the throwing line, with the caller's position and native frames. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- `uncaught` pauses on every throw in the function's code, as `all` does: the engine cannot tell when a value is thrown whether it will be caught.
- A caller frame is shown at the call it waits on, and a frame that has not called out yet has no position, so it is left out of the stack.
- After a pause, the run's CPU budget starts again in full, not where it stopped.
- `this` is not shown for frames, and `Runtime.callFunctionOn` returns `undefined`, so DevTools object previews and some console features don't work.
- Scope objects are copies of the frame's variables taken at the pause. Writes through `setVariableValue` update both, but a write made by evaluated code shows only after the next pause.
- Nothing yet sends the run's result or closes the session at the end. That is slice 3.

## Slice sizing

Large: about 60 KB of C++ to port, with tests per CDP method.
