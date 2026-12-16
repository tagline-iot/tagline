# Implementation slice: obs-docs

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

Reference page and guide for logs, records, traces and replay; propose ADR-0012 for acceptance.

## Requirement IDs

ADR-0012 Consequences, slice 8

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Consequences — documented behaviour and limits | [ADR-0012](../../../adr/0012-observability-for-functions-and-workers.md); `docs/reference`; `docs/guides/test-functions-workers-and-streams.md`. | See the source of truth. | A reference page `functions-observability.md`; the guide walks through a failing function with `logs`, `--trace` and `replay`. | `dokku check --format json` shows no new issues. |

## Scope

### Included

- [Function logs, invocation records, traces and replay](../../../reference/functions-observability.md). It covers `tagline:log`, the server log lines and budget, error responses, records with their limits, API and CLI, traces, host-call timings, event capture, redaction, `replay` and `run --trace`.
- Step 9 of the [hand-testing guide](../../../guides/test-functions-workers-and-streams.md#10-debug-a-failing-function), "Debug a failing function". It covers `orders` with `--capture-events`, a duplicate create, `logs`, `--failed`, `--id`, `replay` with and without `--data`, and `--trace`. Its outputs come from a run against a local server.
- Cross-links:
  - from the router's error rules and local runs;
  - from password hashing to host-call timings;
  - a troubleshooting row for failed invocations.
- An implementation note in ADR-0012. Its status stays Proposed for the owner to accept.

### Excluded

- Changing ADR status without the owner.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `dokku check --format json` shows no new issues. | Passed: 465 issues, the baseline. The guide's commands were run against a local server; the outputs shown are from that run. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- The record limits (1000 rows, 7 days) and the log budget (1 MiB a minute) are not configurable by environment variable yet. The reference page says so.
- Slice 7, the OTLP export, is deferred.

## Slice sizing

Small, last.
