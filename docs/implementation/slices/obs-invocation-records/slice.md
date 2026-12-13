# Implementation slice: obs-invocation-records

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

Record every function and worker invocation in its tenant database, and read the records through the admin API and `tagline-fn logs`.

## Requirement IDs

ADR-0012 Invocation records, slice 3

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Invocation records — bounded table per tenant, API, CLI, follow | [ADR-0012 Invocation records](../../../adr/0012-observability-for-functions-and-workers.md#invocation-records); tenant migrations and maintenance in `src/app/functions/service.zig`; worker runner in `src/app/workers/runner.zig`; stream hub (ADR-0009); `functions/src/remote.zig`. | See the source of truth. | Repository tests: insert, filter, paging, pruning by count and age, log truncation at 16 KiB. Handler tests for both endpoints and auth. Worker test: a failing batch appears as a failed `worker` record. CLI: `logs --failed` and `--follow` against a live server. | `make tagline-host-ci`; `cd functions && zig build test`; a live check with a failing function. |

## Scope

### Included

- `invocations` table in the tenant database, written when an invocation finishes.
- Pruning with the outbox maintenance: newest 1000 and 7 days by default.
- `GET /api/invocations/:tenant` and `/:id`, in `api_metadata`.
- `tagline-fn logs` with `--failed`, `--function`, `--follow` (an admin-only internal stream channel).

### Excluded

- Trace IDs (slice 4) and host timings (slice 5) are columns added later.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; `cd functions && zig build test`; a live check with a failing function. | Not run. |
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

The largest slice; split API and CLI into a follow-up if review needs it.
