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

- `invocations` table in each tenant database (`src/app/repository/impl/invocations_repository.zig`), created when the tenant database opens. `seq` is `AUTOINCREMENT`, so it is a stable cursor after pruning.
- Each invocation's log lines are captured by its log sink (`src/app/functions/invocation_log.zig`): up to 16 KiB of JSON lines, oldest kept, the rest counted in `logs_dropped`. Lines are kept even when the tenant's server-log budget drops them.
- Finished records are queued per tenant from any thread and written in one transaction per tick, and before every read. Retention (`Config.invocation_retention`: 1000 rows, 7 days) is applied with each write and in the prune pass.
- Worker batches are recorded like any outbox delivery, with trigger `worker`.
- `GET /api/invocations/:tenant` (`function`, `status` = `ok`, `failed` or a failure kind, `trigger`, `before`, `after`, `limit`) and `GET /api/invocations/:tenant/:id`, admin only, in `api_metadata`.
- `tagline-fn logs <tenant> [function] [--failed | --status s] [--trigger t] [--limit n] [--follow] [--json]` and `tagline-fn logs <tenant> --id <id>`.

### Excluded

- Trace IDs (slice 4) and host timings (slice 5) are columns added later.
- `--follow` polls once a second instead of streaming over the hub (see the ADR).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; `cd functions && zig build test`; a live check with a failing function. | Passed: functions 91 tests, host CI exit 0. Tests cover the repository (filters, paging, follow, retries, pruning by count and age), the log capture bound, the queue bound, HTTP and retried asynchronous records, a failed worker batch, and both endpoints. Live, with process isolation: a public function's failure answers "the function failed", and `tagline-fn logs` lists it; `--failed`, `--id` (stack `pay.js:4:47` and the log line with its fields) and `--follow` work. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- Records still queued when the process is killed (not stopped) are lost: at most one tick's worth.
- `--follow` shows a record up to a second late.
- `/:id` returns the latest attempt only; earlier attempts are in the list.
- Asynchronous invocations started with `POST /fn/:tenant/:name/async` are recorded with trigger `http`, the trigger they were queued with.

## Slice sizing

The largest slice; split API and CLI into a follow-up if review needs it.
