# Implementation slice: obs-replay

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

Opt-in event capture with redaction, `tagline-fn replay`, and `tagline-fn run --trace`.

## Requirement IDs

ADR-0012 Replay, slice 6

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Replay | [ADR-0012 Replay](../../../adr/0012-observability-for-functions-and-workers.md#replay); `functions/src/manifest.zig`; `functions/src/cli.zig`; `functions/src/remote.zig`. | See the source of truth. | Tests: capture is off by default; redaction of headers and named fields; 24 h retention; `replay` runs the captured event against the deployed version; `--trace` prints each host call. | `cd functions && zig build test`; `make tagline-host-ci`; a live replay of a failed invocation. |

## Scope

### Included

- Manifest `debug.captureEvents`.
- A redacted copy of the event in the record.
- `tagline-fn replay` and `run --trace`.

### Excluded

- Replaying against production data.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`; a live replay of a failed invocation. | Not run. |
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

Medium.
