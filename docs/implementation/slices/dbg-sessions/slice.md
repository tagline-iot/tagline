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

### Excluded

- The CLI (slice 5).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; a live session in Chrome DevTools and in VS Code. | Not run. |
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

Medium.
