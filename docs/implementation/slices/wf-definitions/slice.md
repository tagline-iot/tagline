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

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; `make tagline-host-ci`. | Not run yet. |
| Documentation | always | `dokku check --format json` | Not run yet. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`

## Failure, restart, and resource cases

- See [ADR-0016](../../../adr/0016-workflows-declared-state-machines-over-functions.md#execution).

## Slice sizing

Medium: a parser, a migration, an API.
