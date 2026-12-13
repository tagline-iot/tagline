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

- Reference page, guide section, cross-links from the functions references.

### Excluded

- Changing ADR status without the owner.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `dokku check --format json` shows no new issues. | Not run. |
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

Small, last.
