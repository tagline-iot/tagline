# Implementation slice: doc-refs-docs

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

Document references for function authors: a reference page for `tagline:data` documents with the modeling choices, an example function with related collections, and the extended-reference trigger pattern; propose ADR-0014 for acceptance.

## Requirement IDs

ADR-0014 Consequences, slice 4

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0014 Consequences | [ADR-0014 Consequences](../../../adr/0014-document-references-between-collections.md#consequences) | `docs/reference/` (a `functions-data.md` page, or the section that already covers `db`), `functions/examples/` (an example with posts, users and tags, its deploy case in `deploy.sh`, and a smoke script), `docs/adr/0014-document-references-between-collections.md`. | The example deploys with `functions/examples/deploy.sh` and its smoke script passes against a running server: a page of posts with authors and tags in one call, a reverse lookup by an indexed field, a restricted delete refused, and a `document` trigger that updates copied author names. | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- When to embed, reference or copy fields; how to read `documents` and `included` together; reverse lookups with a declared index; links and `restrict`.
- The example function and its deploy case and smoke script.
- Keeping copied fields current with a `document` trigger, in bounded batches.
- ADR-0014 status and implementation notes.

### Excluded

- New runtime behavior.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Not run yet. |
| Documentation | always | `dokku check --format json` | Not run yet. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `doc-refs-links`.

## Failure, restart, and resource cases

- See [ADR-0014 Consequences](../../../adr/0014-document-references-between-collections.md#consequences).

## Slice sizing

Small to medium: documentation and an example.
