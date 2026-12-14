# Implementation slice: dbg-sessions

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

Debug sessions per tenant: the admin API, one-connection tokens, the WebSocket bridge, and the limits.

## Requirement IDs

ADR-0013 Sessions and access, slice 4

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0013 Sessions and access | [ADR-0013 Sessions and access](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#sessions-and-access); `src/app/http/impl`; `src/app/http/routes.zig`; `src/app/http/api_metadata.zig`; `src/lib/http/stream.zig`. | See the source of truth. | Handler tests: creating a session returns the URLs and a token; a second session for the tenant is refused; the WebSocket needs a valid unused token; CDP messages pass both ways; idle and total limits abort the run and close the socket. A live session with Chrome DevTools pauses at a breakpoint. | `make tagline-host-ci`; a live session in Chrome DevTools and in VS Code. |

## Scope

### Included

- `POST /api/debug/:tenant`, `GET /debug/:tenant/:session` (WebSocket), `DELETE /api/debug/:tenant/:session`.
- Session tokens, limits and their configuration.
- Endpoints in `api_metadata`.

Implemented as:

- `src/app/debug/sessions.zig`: the `Manager`, owned by the functions service. It mints a session with a 32-hex id and a 64-hex token, admits one WebSocket per token, starts the run when the socket opens, and closes the socket (code 1000) after `Tagline.runFinished`. Each session's inbox and outbox are guarded by one mutex. The run waits on a condition; its messages and its end wake the loop through a uv_async. The service closes every session and joins their runs before it stops tenants.
- `Service.prepareDebug` resolves the target without starting it, so a bad target fails the `POST`; `DebugRun.start` takes an end notification; `DebugRun.discard` frees a run that never started. The run now copies its event.
- `src/app/http/impl/debug_handler.zig`: `POST /api/debug/:tenant` (admin) answers `{tenant, session, websocketUrl, devtoolsUrl, expiresAtMs}`, with `wss` when `X-Forwarded-Proto` is `https`. `GET /debug/:tenant/:session?token=` is the WebSocket. `DELETE /api/debug/:tenant/:session` (admin) closes the session. All three are in `api_metadata` and `routes.zig`.
- Limits: `TAGLINE_DEBUG_MAX_SESSIONS` (default 4, 1-64), `TAGLINE_DEBUG_IDLE_TIMEOUT` (10m) and `TAGLINE_DEBUG_SESSION_TIMEOUT` (30m). One session per tenant is the service default. A session past a limit gets close code 1008 and its run is aborted. Client messages are at most 1 MiB, and a socket that falls 16 MiB behind is closed.

### Excluded

- The CLI (slice 5).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; a live session in Chrome DevTools and in VS Code. | Host CI passed (exit 0); 5 new tests: creating returns the URLs and token; a second session for the tenant (409) and one past the server limit (429) are refused, as are unknown targets; a wrong or reused token is refused; CDP passes both ways and the socket closes with code 1000 after the result; idle and total limits close with 1008 and abort the run; a session nobody connects to expires; a client close frame aborts the run; the limits load from the environment.<br>A live server, in thread and in process isolation, driven by a Node CDP client over a real socket: a breakpoint paused the run, an evaluation on the frame, a console line and the result arrived; the token's reuse, a second session, and `DELETE` while paused (run aborted, record `aborted by debugger`) behaved as specified.<br>Not run: Chrome DevTools and VS Code themselves. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- Not yet tried in Chrome DevTools or VS Code; only a CDP client that sends what they send.
- The idle limit counts time without a client message, paused or not. A running function cannot outlast its own timeout, so the difference does not show.
- Sessions live in memory: a restart ends them all.
- The URLs use the `Host` header; behind a proxy that rewrites it, build the URL from the session id and token.

## Slice sizing

Medium.
