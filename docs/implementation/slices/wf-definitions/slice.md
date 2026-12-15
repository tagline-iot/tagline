# Implementation slice: wf-definitions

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
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

The workflow definition language: parse and validate a definition, store its versions in the control database, and serve them over the API.

## Requirement IDs

ADR-0016 Definitions, slice 1

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0016 Definitions | [ADR-0016 Definitions](../../../adr/0016-workflows-declared-state-machines-over-functions.md#definitions) | A definition parser and validator (a new module under `src/app/workflows/`), the control-database migration in `src/app/migrations.zig` (`workflows`, `workflow_versions`), a repository under `src/app/repository/impl/`, handlers and routes, `api_metadata.zig`. | Parsing every state type and the path fields; refusals with a message naming the state: an unknown `next`, an unreachable state, no end, an unknown function, a bad path, the limits (states, branches, depth); versions kept, the newest current; `PUT`, `GET` and `DELETE` with their errors; the migration on an existing control database. | `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- The JSON language of ADR-0016 Definitions, with every state type, so later slices only execute it.
- Versions and the definitions API.

### Excluded

- Running anything (wf-runs).
- Refusing `DELETE` while a run has not ended: runs arrive with wf-runs, which adds the check.

### Notes

- The router's comptime build (`src/lib/http/router.zig`) now raises its evaluation quota: the five new routes passed the default limit.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Passed: functions suite unchanged and green; `make tagline-host-ci` exit 0. New tests: every state type and path field parsed; refusals naming the state (unknown `next`, unreachable, no end, unknown type and fields, bad paths, retry, catch, choice, wait, fail, inside a branch); limits (101 states, 11 branches, depth 4 refused, depth 3 allowed, size); paths `select`; versions kept with the newest current and an unchanged definition keeping its version; the migration on a control database at version 8; `PUT`, `GET`, list, versions and `DELETE` with their errors. Live on a scratch server with an older database: migrated, 201 then 200 for the same definition, 400 `function_not_found` and `invalid_definition` naming the state, 401 without credentials, the three paths in `/openapi.json`, 204 then 404 on delete. |
| Documentation | always | `dokku check --format json` | Passed: 465 issues, the baseline. ADR-0016 Definitions records the fields, defaults and API as built. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `none`

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Medium: a parser, a migration, an API.
