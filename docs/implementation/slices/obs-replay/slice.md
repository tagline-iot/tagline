# Implementation slice: obs-replay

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

Opt-in event capture with redaction, `tagline-fn replay`, and `tagline-fn run --trace`.

## Requirement IDs

ADR-0012 Replay, slice 6

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Replay | [ADR-0012 Replay](../../../adr/0012-observability-for-functions-and-workers.md#replay); `functions/src/manifest.zig`; `functions/src/cli.zig`; `functions/src/remote.zig`. | See the source of truth. | Tests: capture is off by default; redaction of headers and named fields; 24 h retention; `replay` runs the captured event against the deployed version; `--trace` prints each host call. | `cd functions && zig build test`; `make tagline-host-ci`; a live replay of a failed invocation. |

## Scope

### Included

- Manifest `debug.capture_events` (snake_case like the other manifest keys), and `tagline-fn deploy --capture-events`.
- `functions/src/redact.zig`, and the redacted event in a new `event` column. It is cleared after 24 hours (`Retention.max_event_age_ms`).
- `event` in `GET /api/invocations/:tenant/:id`.
- `GET /api/functions/:tenant/:name/versions/:version`, in the OpenAPI document.
- `functions/src/trace_host.zig`, a `Host` that prints each call.
- `functions/src/local.zig`, which `run` and `replay` share.
- `tagline-fn run --trace`.
- `tagline-fn replay <tenant> <id> [--data <path>] [--secret <name>=<value>]`.

### Excluded

- Replaying against production data: storage calls go to `--data` or an empty in-memory store.
- Tracing with `--isolate`.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`; a live replay of a failed invocation. | Passed: functions 98 tests, host CI exit 0. Tests:<br>- capture is off by default and round-trips in the manifest;<br>- redaction of headers, cookies, named fields, JSON bodies and query strings, with numbers kept verbatim;<br>- captured events are cleared before their records;<br>- HTTP and outbox events are captured redacted, and nothing is captured without the flag;<br>- the version endpoint;<br>- the tracing host;<br>- building a replay from the two replies.<br><br>Live, with process isolation:<br>- a failed sign-up stored `{"name":"al","password":"[redacted]"}`;<br>- `replay` ran version 2 locally, printed `kv.get`, and failed with the same `RangeError` at `signup.js:6:78`;<br>- replay of an invocation with no captured event explained why;<br>- replay with `--data` on a copy of the tenant database took the other branch. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- Redaction is best effort. It matches key names, not values, so a secret under another name is kept. Replay runs with the redacted values: a function that checks a redacted password fails differently than it did on the server.
- Replay has no server data unless a copy is passed with `--data`. Secrets must be passed with `--secret`.
- `--trace` shows key names and value sizes, not values. It cannot be combined with `--isolate`.
- Value sizes include the store's one-byte type tag.

## Slice sizing

Medium.
