# Implementation slice: dbg-runs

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

Run a debug target on the server: an in-memory snapshot of the tenant data, a dedicated thread or confined child, time limits that stop while paused, and abort on detach.

## Requirement IDs

ADR-0013 Debug runs, slice 3

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0013 Debug runs | [ADR-0013 Debug runs](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#debug-runs); `src/app/functions/service.zig`; `functions/src/sandbox/`; `functions/src/runtime.zig`; `kvstore`. | See the source of truth. | Service tests: a run reads real data, its KV and document writes and outbox events are gone after it ends; a tenant database over the snapshot limit is refused; a paused run is not killed by its timeout; closing the channel aborts it; the record has trigger `debug`. Sandbox test: CDP frames are relayed through the supervisor and the policy is unchanged. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- Snapshot of the tenant database into memory (SQLite backup), with a size limit.
- Debug runs on a dedicated thread, or in their own child with new frame kinds for CDP.
- Paused time excluded from the CPU budget, the wall-clock timeout and the supervisor deadline.
- Targets: function with an event or a captured invocation, worker batch, cron job.

Implemented as:

- `kvstore.Store.openSnapshot`, over SQLite's online backup, with `databaseBytes` for the limit (`sqlite`, `kvstore`).
- `functions.debug.run.run`: the snapshot, the session in a thread or `Supervisor.invokeDebug` in a child of its own, console lines and `Tagline.runFinished` to the client.
- Sandbox protocol: a debug flag in `invoke`; frame kinds `debug_message`, `debug_close`, `debug_out` and `debug_hold`. The child keeps client messages that arrive while it waits for a host call's reply.
- `Service.startDebug(tenant, target, client)` returns a `DebugRun` on a thread of its own. The target is a function, a worker (a cron worker gets the event of its next firing), or a captured invocation. The record has trigger `debug`. `Config.debug_snapshot_limit_bytes` sets the limit.

### Excluded

- The HTTP endpoints (slice 4).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: sqlite and kvstore tests (a backup copy; a snapshot whose writes stay in memory and that refuses an oversized database), functions 99 and 11 CLI tests, host CI exit 0. Tests cover:<br>- thread mode: a run reads real KV data, and its KV writes and published event are gone after it; console lines and `Tagline.runFinished` reach the client;<br>- process mode: a breakpoint, an evaluation and the result go through the supervisor; a pause of 1.2 s outlives a 200 ms timeout plus the kill grace; a client that leaves aborts the run; the selftest still shows the policy;<br>- service: a debug run sees the real count but leaves it unchanged, its event never runs, and its record has trigger `debug`; a paused run outlives a 100 ms timeout; a client that leaves aborts it; a captured invocation and a cron worker as targets; unknown targets, a missing event and an oversized database refused. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- A debug sandbox's waits sleep instead of blocking: from 0.2 ms, doubling to 5 ms. A paused child wakes up to 200 times a second, and a host call's reply can wait up to 5 ms. Only debug children do this.
- The supervisor checks the client for messages every 10 ms while the child runs.
- Callers must join every `DebugRun` before the service is freed, and keep the client usable until then. Slice 4's session manager does this.
- Secrets, JWKS and stream tokens are the real ones: only tenant data is copied.

## Slice sizing

Large.
