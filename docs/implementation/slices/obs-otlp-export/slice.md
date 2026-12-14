# Implementation slice: obs-otlp-export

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

Optional OTLP/HTTP export of records as spans and log lines as logs.

## Requirement IDs

ADR-0012 Export, slice 7

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Export (optional) | [ADR-0012 Export](../../../adr/0012-observability-for-functions-and-workers.md#export-optional); `src/lib` for the exporter, `src/app` for what is exported. | See the source of truth. | Tests against a fake collector: spans with trace and parent IDs, retries bounded, nothing sent when the endpoint is unset. | `make tagline-host-ci`; a live run against an OpenTelemetry collector. |

## Scope

### Included

- Exporter in `src/lib`, off unless `TAGLINE_OTLP_ENDPOINT` is set.
- A bounded queue; full means drop and count.

### Excluded

- Metrics export.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-ci`; a live run against an OpenTelemetry collector. | Not run. |
| Documentation | always | `dokku check --format json` | Not run. |

## State

- Status: `deferred`: skipped on 2026-12-14 by the owner's decision, until a collector is needed
- Owner review: `pending`
- Last workflow result: `none`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- None recorded yet.

## Slice sizing

Optional; can wait until someone runs a collector.
