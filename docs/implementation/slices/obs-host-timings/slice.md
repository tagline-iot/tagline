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

- Counters in the invocation, filled around each host call.
- A `host` object in the record and in the completion log line.

### Excluded

- Spans per call.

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

Small.
