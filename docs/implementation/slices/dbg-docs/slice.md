# Implementation slice: dbg-docs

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

Reference page and guide step for the debugger; propose ADR-0013 for acceptance.

## Requirement IDs

ADR-0013 Consequences, slice 6

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0013 Consequences | [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences); `docs/reference`; `docs/guides/test-functions-workers-and-streams.md`. | See the source of truth. | A reference page `functions-debugger.md`; a guide step that debugs a failing function in Chrome DevTools and VS Code. | `dokku check --format json` shows no new issues. |

## Scope

### Included

- Reference page, guide step, cross-links from the observability page.

Implemented as:

- [The function debugger](../../../reference/functions-debugger.md): sessions, `tagline-fn debug` and the API, attaching Chrome DevTools and VS Code, what the debugger does, time while paused, limits and their settings, and known gaps.
- Guide step 9, *Step through it on the server*: debug the failed `orders` invocation with `--invocation`, in DevTools and in VS Code, then find its `debug` record.
- The observability page's Replay section links to the debugger.

### Excluded

- Changing ADR status without the owner.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `dokku check --format json` shows no new issues. | Passed: no new issues (465, the baseline). The guide's server side was checked live: the `orders` failure, `tagline-fn debug acme --invocation <id>`, a CDP client with pause on all exceptions paused at the built-in `create` with `handler (orders.js)` below it, the run ended with the same error, and `tagline-fn logs acme orders --trigger debug` listed it. The Chrome DevTools and VS Code steps have not been run. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- The guide's Chrome DevTools and VS Code steps have not been run in those tools.
- ADR-0013 stays Proposed until its owner accepts it.

## Slice sizing

Small, last.
