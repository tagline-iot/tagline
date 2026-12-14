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

- `functions/src/trace.zig`: trace IDs, and W3C `traceparent` parsing and formatting.
- `Context.trace_id` and `parent_id`, carried to sandboxed children; `context.traceId` and `context.parentInvocationId` in JS (null when absent).
- Envelope fields `traceId` and `parentId`; invalid values are dropped. Envelopes without them stay readable and start a new trace.
- `LocalHost.publish` puts the publishing invocation's trace and ID in envelopes for function destinations.
- HTTP (sync and async) joins a valid `traceparent`; sync responses return one. `X-Request-Id` is logged with the invocation.
- `trace_id` in function log lines; `trace_id`, `parent_id` and `request_id` in `invocation_completed`/`invocation_failed`. The logger now omits null fields.
- Records get `trace_id` and `parent_id` columns (added to a table from slice 3 if missing), `?trace=` in the list API, `traceId`/`parentId` in JSON, and `tagline-fn logs --trace`.

### Excluded

- Export (slice 7).
- Linking document-triggered invocations to the writer (needs kvstore change-feed columns).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; a live chain HTTP → outbox → function. | Passed: host CI exit 0, functions 93 tests. Tests: `traceparent` parsing (valid, later versions, invalid), envelopes with and without a trace, the sandbox carries the trace to JS, and a chain HTTP → `first` → `second` → `third` shares one trace with each parent set and `context.traceId` seen by the last. Live, with process isolation: a request with a `traceparent` got it back with the invocation's span; `tagline-fn logs --trace` listed `orders` and both attempts of `audit`; `--id` showed the parent; the server log had `trace_id` and `request_id`. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- Document-triggered invocations start a new trace instead of joining the writer's.
- Stream client events start a new trace; a page could pass one with its message later.
- The async endpoint does not return a `traceparent` (its response is only the invocation ID).
- The `traceparent` flags are not kept: responses always say sampled (`01`).

## Slice sizing

Medium: touches every trigger path, each with a test.
