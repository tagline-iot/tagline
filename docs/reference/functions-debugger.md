# The function debugger

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Debug sessions](#debug-sessions)
- [Starting a session](#starting-a-session)
- [Attaching](#attaching)
- [Limits](#limits)
- [Known gaps](#known-gaps)

</details>
<!-- docs-nav:end -->

What a debug session is, how to start one, how to attach Chrome DevTools or
VS Code, and what the debugger can and cannot do. The design is in
[ADR-0013](../adr/0013-debugger-for-functions-workers-and-jobs.md).

## Debug sessions

A debug session runs one function once, on the server, under a debugger
that you attach over a WebSocket. The debugger speaks the Chrome DevTools
Protocol (CDP).

- **What runs:** the function's active version, or a version you name, with
  its manifest, grants and secrets.
- **The event:** one of:
  - an event you pass;
  - the captured event of an invocation (the function must be deployed
    with `--capture-events`; see
    [Replay](functions-observability.md#replay));
  - for a cron worker, the batch of its next firing.

  A worker that reads MQTT needs an event or an invocation.
- **Nothing is kept.** The run reads the tenant's real data, but writes go
  to an in-memory copy of the tenant database taken when the run starts:
  KV, documents, transactions and published events. The copy is discarded
  when the run ends. Nothing is written and no event is delivered.
- **Real callers are not affected.** The run has its own thread, or its own
  sandboxed process under `TAGLINE_FUNCTION_ISOLATION=process`. It never
  takes a worker from the pool.
- **Its record:** the run is recorded with trigger `debug` and an ID that
  starts with `debug:`. It appears in `tagline-fn logs`.
- **Its end:** when the run ends, the client gets `Tagline.runFinished` with
  the result or the error, and the socket closes with code 1000. A client
  that disconnects aborts the run, which ends with `aborted by debugger`.

## Starting a session

### tagline-fn debug

```sh
tagline-fn debug <tenant> [function] [event-json] [--invocation <id>] [--worker <name>] [--version <n>] [--source <file>] [--json] [server options]
```

| Form | Runs |
|---|---|
| `tagline-fn debug acme orders '{"id":"o-1"}'` | `orders` with that event |
| `tagline-fn debug acme orders` | `orders` with the event `null` |
| `tagline-fn debug acme --invocation <id>` | the invocation's function and version with its captured event |
| `tagline-fn debug acme --worker nightly` | a cron worker's function with its next batch |
| `--version <n>` | that version instead of the active one |
| `--source <file>` | your copy of the function's file: see [Breakpoints in your own file](#breakpoints-in-your-own-file) |

The command prints when the session ends, a DevTools URL, a VS Code attach
entry and the WebSocket URL:

```text
Debug session 6986…f84 for acme/orders, until 09:39:09 UTC. Its URL admits one connection.

Chrome: paste into the address bar
  devtools://devtools/bundled/js_app.html?v8only=true&ws=127.0.0.1:9080/debug/acme/6986…f84%3Ftoken%3Dfea3…

VS Code: add to "configurations" in .vscode/launch.json, then start it
{
  "type": "node",
  "request": "attach",
  "name": "tagline acme/orders",
  "websocketAddress": "ws://127.0.0.1:9080/debug/acme/6986…f84?token=fea3…",
  "continueOnAttach": true
}

WebSocket (any CDP client): ws://127.0.0.1:9080/debug/acme/6986…f84?token=fea3…
```

`--json` prints the server's answer instead.

### API

| Endpoint | Auth | Does |
|---|---|---|
| `POST /api/debug/:tenant` | admin | Creates a session. Body: `{function \| worker, version?, event? \| invocationId?, sourceUrl?}`. Answer (201): `{tenant, session, websocketUrl, devtoolsUrl, expiresAtMs}` |
| `GET /debug/:tenant/:session?token=…` | the token | The session's WebSocket |
| `DELETE /api/debug/:tenant/:session` | admin | Closes the session and aborts its run (204) |

- The `POST` checks the target. An unknown function, worker or invocation
  is 404. An invocation without a captured event is 409
  `event_not_captured`.
- The token is minted with the session and admits one connection. DevTools
  cannot send admin credentials on a WebSocket, so the token carries the
  access. Treat the URLs as secrets until the session ends.
- The URLs are built from the request's `Host` header, with `wss` when
  `X-Forwarded-Proto` is `https`. Behind a proxy that rewrites `Host`, build
  them from the session ID and token.

## Attaching

The run starts when the WebSocket opens. It then waits before its first
statement until the debugger says it is ready (`Runtime.runIfWaitingForDebugger`),
so breakpoints can be set before any code runs.

- **Chrome DevTools:** paste the `devtools://` URL into a Chrome or Chromium
  address bar. Chrome does not open `devtools://` links from other pages.
  Open the function's file (`orders.js`) under *Sources*, set breakpoints,
  then resume. DevTools tells the run to start when it attaches.
- **VS Code:** add the printed entry to `.vscode/launch.json` and start it
  from *Run and Debug*. `continueOnAttach` lets the run start at once; set
  breakpoints in the loaded `orders.js`, or use *Pause on exceptions*.
- **Other clients:** any CDP client that can send
  `Runtime.runIfWaitingForDebugger`.

A URL works once. To debug again, create another session.

Only the session's own run is debugged. Requests from a browser or any
other caller run as usual and never stop at a breakpoint.

### Breakpoints in your own file

Without `--source`, the debugger calls the function's script
`<function>.js`. An editor does not know that name, so breakpoints set in
your local file do not apply. Set them in the loaded script instead
(*Loaded Scripts* in VS Code, *Sources* in DevTools).

With `--source <file>` (`sourceUrl` in the API: a `file://` URL), the
debugger calls the script by your file's URL. VS Code and DevTools then
open your file when the run pauses, and breakpoints you set in it apply.
The file should be the version that was deployed: lines are matched by
number.

```sh
tagline-fn debug acme todos --source functions/examples/todo.js
```

### From the editor with F5

In this repository, VS Code (or VSCodium) can debug the function in the open
file against a request you just made:

1. Deploy the function with `--capture-events`, so the server records its
   requests. The task *Tagline: deploy current file* does this for the open
   file: it deploys it as its function again, with the function's current
   triggers and grants and capture turned on.
2. Make the request: in a browser, with curl, or wait for its trigger.
3. Open the function's file, choose *Tagline: debug current file* in *Run
   and Debug*, set breakpoints, and press F5. When the function's files
   have changed since it was deployed, F5 deploys them first, as the
   deploy task does. A compile error stops it there, and is listed in
   *Problems*.
4. The task terminal lists the last 3 requests, newest first. Press Enter
   for the latest. The run replays it and stops at your breakpoints.
5. The terminal shows the function's log lines and, when the run ends,
   its result: the HTTP status, the content type and the body (the first
   2,000 characters), or the error. The log lines are in the *Debug
   Console* too, each with the line that wrote it.

The entry runs `functions/tools/tagline-debug.mjs <file>`, which you can
also run from a terminal (`functions/tools/tagline-deploy.mjs <file>` is
the deploy task). Both find the function the file is: the deployed function
whose source has the file's SHA-256; otherwise the one the file was
deployed or debugged as before, the file's optional `@tagline-function`
annotation, the one named like the file, or the one you choose in the
terminal. The choice is kept in
`~/.cache/tagline-debug/links.json`. Requests to earlier versions are
listed too, marked with their version (`made to @3`), and replayed against
the version deployed now: a request made just before a change can be
debugged after it. With `TAGLINE_DEBUG_DEPLOY=0`, F5 does not deploy:
it debugs the deployed version, and warns that lines may be off when the
files differ. It creates the session with the file
as `sourceUrl` and relays it to `ws://127.0.0.1:9229/`, where the editor
attaches. Stopping the debugger closes the session.

If the deployed function name differs from the file name, add this optional
comment to the entry file so deploy and debug can select it without guessing:

```js
// @tagline-function tenant=acme name=lns-payload-dashboard
```

The annotation supplies the tenant and deployed function name. An explicit
`TAGLINE_TENANT` environment variable takes precedence over its tenant. Files
without an annotation continue to use source matches, remembered associations,
and the file name before asking you to choose.

The replay is a copy: the caller has already had its answer, and what the
run writes is discarded. Capture also removes cookies, tokens, passwords
and authorization headers ([Replay](functions-observability.md#replay)),
so a request that needs a sign-in replays signed out and is turned away.

**`<name>.debug.mjs`** next to the file fixes that, and is optional. It can
export:

- `replay`, an async function `(event, context) => event`: it gets each
  recorded request before it is sent, and can sign it in again;
- `events`, async functions `(context) => event`, offered after the
  recorded requests: requests prepared in code, for when there is none to
  replay yet.

`context` is `{base, tenant, name, admin, fail}`;
`functions/tools/debug-events.mjs` has helpers for cookies and request
events. [`todo.debug.mjs`](../../functions/examples/todo.debug.mjs) signs
in as alice in both.

To choose without the prompt, give the request's number or ID (or a
prepared event's name) as the second argument or in `TAGLINE_DEBUG_EVENT`.
The script reads `TAGLINE_URL`, `TAGLINE_ADMIN_USER`, `TAGLINE_ADMIN_PASS`,
`TAGLINE_TENANT` (`acme`), `TAGLINE_DEBUG_PORT` (`9229`),
`TAGLINE_DEBUG_DEPLOY` and `TAGLINE_FN` (the `tagline-fn` it deploys with;
`functions/zig-out/bin/tagline-fn`).

### Functions of several files

A function deployed with the files it imports ([ADR-0006
Bundles](../adr/0006-functions-runtime-lambda-style-handlers-on-quickjs-and-sqlite.md#bundles))
is debugged file by file: with `--source` (or F5), each imported file is
shown at its place next to the entry file, and breakpoints set in any of
them apply. Pressing F5 in an imported file debugs the function it belongs
to, starting from its entry; *Tagline: deploy current file* deploys that
entry with its files. *Tagline: check current file* (`tagline-fn check
<file>`) compiles the function's files as a deploy would, without deploying,
and lists syntax errors and imports that cannot be resolved in *Problems*.
The todos example is split this way: `todo.js` and
`todo/state.js`, `todo/auth.js`, `todo/views.js`.

### What the debugger does

- Breakpoints by line, set and removed at any time. Conditions on
  breakpoints are ignored.
- Pause, resume, step over, step into and step out.
- The call stack, with each frame's local and closure variables and the
  globals.
- Evaluating expressions in a frame, and changing a variable's value.
- Pausing on exceptions where the value is thrown. *Caught exceptions*
  pauses on every throw in the function's code. *Uncaught exceptions*
  pauses only when no `try` block of the function's own code will catch
  it. An error that the `tagline:http` router turns into a 500 is
  uncaught. A `try` with only `finally`, or a `catch` block that throws,
  does not count as catching.
- The function's log lines in the console, at every level (also those
  below the manifest's `log_level`, which the server's log still leaves
  out), each with the line that wrote it.
- The result, or the error, as `Tagline.runFinished`. DevTools and VS Code
  ignore this event; the run's record has the same result
  (`tagline-fn logs <tenant> --trigger debug`).

Built-in modules (`tagline:http`, …) appear in the stack, but stepping does
not stop in them and breakpoints cannot be set in them.

### Time while paused

While the run is paused, its timeout, its CPU budget and the sandbox's kill
timer stop. Between pauses they count as usual, so a function that runs
past its timeout fails as it would for a real caller. After a pause, the
CPU budget starts again in full.

## Limits

| Limit | Default | Setting |
|---|---|---|
| Sessions per tenant | 1 | — |
| Sessions per server | 4 | `TAGLINE_DEBUG_MAX_SESSIONS` (1-64) |
| Time without a debugger message | 10 minutes | `TAGLINE_DEBUG_IDLE_TIMEOUT` (`5m`, `1h`) |
| Time in total | 30 minutes | `TAGLINE_DEBUG_SESSION_TIMEOUT` |
| Tenant database size | 64 MiB | — |
| A debugger message | 1 MiB | — |

- A session past a time limit is closed with code 1008 and its run aborted.
  A session nobody connects to ends the same way.
- A second session for a tenant is refused with 409 `session_exists`; one
  past the server's limit with 429 `too_many_sessions`. Close the first
  with `DELETE`, or let it end.
- A tenant database larger than 64 MiB cannot be copied, and the run fails
  at once with a message that says so. Debug a copy with
  [`tagline-fn replay --data`](functions-observability.md#tagline-fn-replay)
  instead.
- Sessions live in memory: a server restart ends them.

## Known gaps

- *Uncaught exceptions* sees only the calls on the stack. After an
  `await`, the function that awaits is not on it, so an exception thrown
  there pauses even when that caller catches it. A `.catch()` on a promise
  is not seen either.
- `this` is not shown in frames, and DevTools object previews are limited.
- A variable changed by evaluated code shows its new value after the next
  pause.
- Secrets, JSON Web Key Sets and stream tokens are the real ones; only the
  tenant's data is copied. `fetch` calls go out as they would for a real
  run.
- Not served: profiling, heap snapshots and source maps. Real invocations
  cannot be paused.
