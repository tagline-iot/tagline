# Implementation slice: obs-host-timings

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

Count and time host calls by kind and store them with each invocation.

## Requirement IDs

ADR-0012 Host-call timings, slice 5

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Host-call timings | [ADR-0012 Host-call timings](../../../adr/0012-observability-for-functions-and-workers.md#host-call-timings); the host vtable in `functions/src/host.zig`; `Outcome` in `functions/src/runtime.zig`. | See the source of truth. | Runtime test: a handler that calls KV twice and hashes a password reports those counts. Record and `invocation_completed` carry the totals. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `CallKind` and `CallTimings` in `functions/src/host.zig`. `Host` times every call through its vtable when it has timings. The runtime also times password hashing and verifying. `Outcome.host_calls` returns the counts.
- The sandboxed child sends the counts with its outcome. The supervisor checks them.
- Records get a `host_calls` column, added to a table from an earlier build if it is missing. It appears as `hostCalls` in `GET /api/invocations/:tenant/:id`, and as a `host calls:` line in `tagline-fn logs --id`.
- `host_calls` and `host_ms` totals in `invocation_completed` and `invocation_failed`.

### Excluded

- Spans per call.
- Host calls in list results; they are only in the full record.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: functions 94 tests, host CI exit 0. Tests:<br>- a handler that makes two KV calls and hashes a password reports those counts, and the password time is above zero;<br>- the sandbox returns the child's counts;<br>- records format with microsecond milliseconds, and the largest values fit;<br>- a slice 3 table gains the new columns;<br>- a published chain records `kv` and `transactions` counts.<br><br>Live, with process isolation, on the slice 4 database: a sign-up showed `kv 2 in 1.047 ms, passwords 1 in 139.394 ms`; the log line had `host_calls` and `host_ms`; older records printed without host calls. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- With process isolation, KV and document times include the round trip to the supervisor. They are what the function waited for, not the database time alone.
- `host_ms` in the log line is whole milliseconds, like `duration_ms`. The record keeps microseconds.

## Slice sizing

Small.
