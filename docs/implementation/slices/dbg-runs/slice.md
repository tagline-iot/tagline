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

### Excluded

- The HTTP endpoints (slice 4).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Not run. |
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

Large.
