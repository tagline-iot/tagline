# Implementation slice: obs-structured-logs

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

Keep log fields as JSON, add `log.child()`, a per-function `logLevel`, and a per-tenant log budget.

## Requirement IDs

ADR-0012 Structured logs, slice 2

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Structured logs — fields, child loggers, level per function, bounded volume | [ADR-0012 Structured logs](../../../adr/0012-observability-for-functions-and-workers.md#structured-logs); `LogSink` and `writeLog` in `functions/src/runtime.zig`; `functions/src/manifest.zig`; `writeLog` in `src/app/functions/service.zig`; `src/lib/logger.zig`. | See the source of truth. | Runtime tests: a trailing object becomes fields, nested child fields merge, levels below `logLevel` are dropped before formatting. Manifest tests for `logLevel`. Service test: past the tenant budget, lines are dropped and one `log_dropped` line reports the count. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `LogSink.write` receives fields as JSON object text (borrowed; empty for none) next to the message; the sandbox's log frame carries them too.
- Fields over 4 KiB become `{"fields":"[too large]"}`; unserializable fields (cycles, BigInt) become `{"fields":"[unserializable]"}`.
- `log.child(fields)` in `tagline:log`; `console.*` unchanged.
- Manifest `log_level` (`debug`, `info`, `warn`, `error`), carried to the runtime as `Limits.min_log_level`; `tagline-fn deploy --log-level`. It is written to the canonical manifest only when it is not `info`, so existing versions keep their form.
- A per-tenant byte budget per minute in the service (`Config.log_bytes_per_minute`, 1 MiB by default; `src/app/functions/log_budget.zig`). Dropped lines are counted and reported by one `log_dropped` line when logging resumes.

### Excluded

- Storing lines in records (slice 3).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: functions 81 + 8, host CI exit 0. Live, with process isolation: `log.child({orderId}).info("paid", {amount})` reaches the server log with `attrs: {orderId, amount}`; `console.log` lines have no `attrs`; a debug line appears with `--log-level debug` and is dropped after redeploying with `info`. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- The budget is not yet exposed as an environment variable.
- `tagline-fn run` without a manifest keeps every level (`min_log_level` 0), so local runs show debug lines.

## Slice sizing

Small: one JS API change, one manifest field, one limit.
