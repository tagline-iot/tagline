# Implementation slice: obs-trace-context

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

Link invocations into traces: W3C `traceparent` on HTTP, trace and parent IDs through outbox events, triggers and workers.

## Requirement IDs

ADR-0012 Traces, slice 4

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Traces — propagation, logging, records, JS context | [ADR-0012 Traces](../../../adr/0012-observability-for-functions-and-workers.md#traces); `Context` in `functions/src/runtime.zig`; `functions/src/envelope.zig`; the outbox, change feed and stream event paths in `src/app/functions/service.zig`. | See the source of truth. | Tests: a valid `traceparent` is joined and returned, an invalid one starts a new trace; an outbox event and a document change carry the trace to the next invocation; `context.traceId` in JS; `tagline-fn logs --trace` lists a chain of three. | `make tagline-host-ci`; a live chain HTTP → outbox → function. |

## Scope

### Included

- Trace and parent IDs in `Context`, the envelope, log fields and records.
- Envelope versions stay readable: events without IDs start a new trace.

### Excluded

- Export (slice 7).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; a live chain HTTP → outbox → function. | Not run. |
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

Medium: touches every trigger path, each with a test.
