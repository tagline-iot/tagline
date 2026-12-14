# ADR-0013: Debugger for functions, workers and jobs

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-14  
## Context

[ADR-0012](0012-observability-for-functions-and-workers.md) gave functions
records, traces and a local replay. It left a live debugger out of scope until
quickjs-ng gained one. A failure that only happens with the server's data, or
in code that is hard to reach with logs, still means guessing: add a log line,
deploy, run, read, repeat.

Two pieces of work make a debugger practical now:

- **Engine hooks.** quickjs-ng [PR #1421](https://github.com/quickjs-ng/quickjs/pull/1421)
  adds a statement-level trace callback (`JS_SetDebugTraceHandler`), stack and
  variable access (`JS_GetStackDepth`, `JS_GetLocalVariablesAtLevel`,
  `JS_SetVariableAtLevel`) and evaluation in a frame (`JS_EvalInStackFrame`).
  The `OP_debug` opcode is emitted only for code parsed while a handler is
  set, so code compiled without one runs as before. Without that gating, a
  benchmark in the PR measured about 3.5% slower JavaScript. The PR is open
  and not in v0.18.0, the version this repository uses.
- **A debugger on those hooks.** [G-Yong/QuickJS-Debugger](https://github.com/G-Yong/QuickJS-Debugger)
  (MIT) speaks the Chrome DevTools Protocol (CDP) over a WebSocket. Chrome
  DevTools and VS Code attach to it with line breakpoints, stepping, scopes,
  variable reads and writes, and evaluation. It is about 100 KB of C++:
  - a WebSocket server;
  - a CDP handler that parses messages and dispatches by domain;
  - a debug session that checks breakpoints and steps in the trace callback,
    and blocks there while paused.

It is a single-process tool for one script. This server runs many tenants'
functions on a shared worker pool, optionally each in a confined child
process ([ADR-0007](0007-process-isolation-for-function-execution.md)). A
paused function holds whatever runs it, and its time limits keep counting.

## Decision

Functions, worker batches and cron jobs can be debugged from Chrome DevTools
or VS Code, through a WebSocket per tenant and debug session. A session starts
its own **debug run**. A real invocation never pauses.

### Engine hooks

- PR #1421's changes to `quickjs.c`, `quickjs.h` and `quickjs-opcode.h` are
  carried as the unified diff `quickjs/patches/debugger-api.diff`, applied on
  v0.18.0 by `quickjs/tools/patch_quickjs.zig`. The tool writes patched
  copies of all three files. Each hunk's text must match exactly once, so an
  upgrade that moves the code fails the build.
- One fix on top of the PR, as a text patch: `JS_EvalInStackFrame` could not
  see `let`/`const` bindings declared after the first one in the innermost
  scope. It should be offered upstream.
- Additions of our own, in `quickjs/patches/debugger-frames.diff`:
  - `JS_GetStackFrameInfo` gives any frame's script, function and position,
    so a pause shows where each caller is;
  - `JS_Throw` calls the trace callback with `JS_DEBUG_TRACE_EXCEPTION`
    before a value is thrown, at the innermost JavaScript frame, for pause
    on exceptions; `JS_GetDebugThrownValue` reads the value;
  - `throw` records its position, so the pause is on the right line.
- In `quickjs/patches/debugger-catch.diff`, `JS_DebugFrameCatches` says
  whether a frame has a `try` block that would catch an exception thrown
  now, for pause on uncaught exceptions. A running frame's stack pointer
  is a C local, so each frame records it in a new `debug_sp` field:
  wherever it records its PC (a counted text patch, 68 places), at
  statement hooks, and when a coroutine resumes. A catch offset on the
  recorded stack is an active `try`. The marker of a `for-of` loop, and a
  handler that only runs `finally` and rethrows, do not catch.
- The patches are removed when upstream merges the PR. Each engine upgrade
  re-applies them, and the engine tests show whether they still work.
- `quickjs/src` gets Zig bindings for the hooks, with tests in the quickjs
  package.
- Only debug runs set a trace handler. Every invocation already gets a fresh
  runtime, so other code is compiled without `OP_debug` and pays nothing.

### Debugger core in Zig

The debugger is a Zig port of QuickJS-Debugger's session and CDP handler, in
`functions/src/debug/`. The copyright notice is kept in the ported files and
in `THIRD_PARTY_NOTICES`.

- **CDP methods:**
  - `Debugger`: `enable`, `setBreakpointByUrl`, `removeBreakpoint`,
    `setBreakpointsActive`, `pause`, `resume`, `stepOver`, `stepInto`,
    `stepOut`, `evaluateOnCallFrame`, `setVariableValue`,
    `getScriptSource`, `setPauseOnExceptions`;
  - `Runtime`: `enable`, `getProperties`, `evaluate`,
    `runIfWaitingForDebugger`.

  Other methods answer an empty result, so clients don't fail.
- **Events:** `scriptParsed`, `paused`, `resumed`.
- **Channel:** the core talks to one channel: send a message, receive one
  (blocking while paused), and poll for one (at statements while running,
  for `pause` and breakpoint changes). The same core runs in a worker thread
  and in a sandboxed child.
- **Built-in modules** (`tagline:http`, …) are reported as scripts so their
  frames show in the stack. Stepping does not stop in them, and breakpoints
  cannot be set in them.
- **Start:** a run waits before its first statement until the client sends
  `Runtime.runIfWaitingForDebugger`, so breakpoints can be set before any
  code runs.
- **One thread:** unlike the original, the core runs on the run's own
  thread. Paused, it waits on the channel and evaluates where the engine
  is; running, it polls the channel at each statement. Objects the client
  sees stay live while paused, and their properties are read when asked
  for, without calling getters.
- **Exceptions:** `setPauseOnExceptions` with `all` or `caught` pauses
  where a value is thrown in the function's code, not in built-in modules.
  `uncaught` pauses there only when no frame of the function's own code
  catches it (`JS_DebugFrameCatches`). Frames of built-in modules do not
  count: the `tagline:http` router catches every handler error to answer
  500, and the developer wants that error. The frames on the stack are
  all that is seen. An exception after an `await` has no awaiting caller
  on the stack, so it pauses even when that caller catches it.

### Debug runs

A debug session names what to run:

| Target | Event |
|---|---|
| A function | An event given in the request, or the captured event of an invocation ([ADR-0012 Replay](0012-observability-for-functions-and-workers.md#replay)) |
| A worker | A batch given in the request, or a captured batch |
| A cron job | A scheduled event, as the cron worker would build it |

- The run uses the active version, or a given one, with the target's
  manifest, grants and secrets.
- **Nothing is kept.** The run reads the tenant's real data, but its writes
  go to an in-memory snapshot of the tenant database taken when it starts:
  KV, documents, transactions and outbox events. The snapshot is discarded
  when the run ends, so nothing is written or delivered. A transaction on
  the real database was considered and rejected: it would hold the tenant's
  write lock for as long as the run is paused, which blocks every real write
  to that tenant.
- **Size limit:** a tenant database larger than the snapshot limit (64 MiB
  by default) cannot be debugged on the server. Use `tagline-fn replay
  --data` with a copy instead.
- **Isolation:** the run uses the server's isolation mode. In thread mode it
  runs on a dedicated debug thread, never on the shared pool. In process
  mode it runs in its own confined child, and CDP messages travel over the
  child's existing socket as new frame kinds. The supervisor relays them
  without reading them.
  - The child's storage calls already go to the supervisor, so the
    snapshot lives in the server process in both modes.
  - The child may not call `poll`. Its end of the socket is made
    non-blocking before it starts, so looking for a client message is one
    `read`; waits back off with `nanosleep`. The policy is unchanged.
  - The child tells the supervisor when the run waits for the client
    (`debug_hold`), and the supervisor's kill timer stops meanwhile.
- **Console and result:** the function's log lines, at every level, also
  reach the client as `Runtime.consoleAPICalled`. The session sends them,
  with a stack trace of the function's own frames, so the line that wrote
  each one is shown. Lines below the manifest's level still do not reach
  the server's log. When the run ends, the client gets
  `Tagline.runFinished` with the result or the error.
- **Time limits:** while paused, the run's CPU budget, its wall-clock
  timeout and the supervisor's kill timer stop. Between pauses they count
  as usual.
- **Session ends:** when the client disconnects, the run is aborted. The
  trace callback returns non-zero and the engine throws "aborted by
  debugger". When the run ends, the session sends its result or error and
  closes.
- **Records:** a debug run is recorded with trigger `debug`, so it is never
  mistaken for real traffic.

### Sessions and access

- `POST /api/debug/:tenant` (admin) creates a session:
  - the body is `{function | worker, version?, event? | invocationId?}`;
  - the answer is `{session, websocketUrl, devtoolsUrl, expiresAtMs}`.
- `GET /debug/:tenant/:session?token=…` is the WebSocket. The token is
  minted with the session, is valid for one connection, and expires with
  it. DevTools cannot send admin credentials on a WebSocket, so the token
  carries the access.
  - Creating the session checks the target; the run starts when the
    WebSocket opens and waits there for the client.
  - The socket closes with code 1000 after `Tagline.runFinished`.
- `DELETE /api/debug/:tenant/:session` (admin) closes a session and aborts
  its run.
- **Limits** (configurable):
  - one session per tenant at a time;
  - four sessions per server (`TAGLINE_DEBUG_MAX_SESSIONS`);
  - 10 minutes without a client message (`TAGLINE_DEBUG_IDLE_TIMEOUT`);
  - 30 minutes in total (`TAGLINE_DEBUG_SESSION_TIMEOUT`).

  A session past a limit is aborted and closed with code 1008.
- `tagline-fn debug <tenant> <function> [event] [--invocation <id>]
  [--worker <name>]` creates a session. It prints the DevTools URL and a
  VS Code `launch.json` attach entry that uses `websocketAddress`.

### Out of scope

- Pausing real invocations. A later ADR may add it behind its own flag,
  with the cost to real callers spelled out.
- Keeping a debug run's writes.
- Profiling and heap snapshots: the CDP `Profiler` and `HeapProfiler`
  domains are not served.
- Source maps: functions are deployed as written.

### Implementation slices

Listed in [SLICES.md](../implementation/SLICES.md#debugger-adr-0013), in
dependency order:

1. [dbg-engine-hooks](../implementation/slices/dbg-engine-hooks/slice.md)
2. [dbg-core](../implementation/slices/dbg-core/slice.md)
3. [dbg-runs](../implementation/slices/dbg-runs/slice.md)
4. [dbg-sessions](../implementation/slices/dbg-sessions/slice.md)
5. [dbg-cli](../implementation/slices/dbg-cli/slice.md)
6. [dbg-docs](../implementation/slices/dbg-docs/slice.md)

## Consequences

- **Server-side debugging without risk to data or traffic.** A session sees
  real data and the deployed code, but cannot change either, and real
  callers never wait on it.
- **The engine patches are about 800 lines.** Each quickjs-ng upgrade must
  re-apply them until upstream merges PR #1421. If upstream merges a
  different API, the bindings change, but the core's channel and CDP surface
  do not.
- **Bytecode format:** the patch adds two opcodes (254 of 256 used) but
  does not bump `BC_VERSION`. Functions are deployed as source and compiled
  per run, and the built-in modules are compiled by the same patched engine
  at build time, so no stored bytecode is affected.
- **Memory:** a debug run holds a snapshot of its tenant database, up to the
  limit, for the session's lifetime. That and the per-server session limit
  bound the cost.
- **A paused process-mode child** keeps its process and file descriptors.
  The session limits bound that too.
- **The sandbox policy is unchanged:** relaying CDP adds frame kinds on the
  existing socket and no new system calls. The sandbox test must show this.
- **Revisit:**
  - when PR #1421 is merged, or replaced by another API;
  - when debugging live traffic is needed;
  - when tenant databases often exceed the snapshot limit.
