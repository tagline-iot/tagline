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

- `LogSink.write` receives fields as a JSON object (borrowed) next to the message.
- `log.child(fields)` in `tagline:log`; `console.*` unchanged.
- Manifest `logLevel`: `debug`, `info`, `warn`, `error`.
- A token bucket per tenant in the service, in bytes per minute, configurable.

### Excluded

- Storing lines in records (slice 3).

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

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- None recorded yet.

## Slice sizing

Small: one JS API change, one manifest field, one limit.
