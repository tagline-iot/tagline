# Implementation slice: link-actions-store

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

The `nullify` and `cascade` rules in kvstore: the schema migration, the conflict check against `restrict`, the outbox event a delete enqueues, and one bounded batch.

## Requirement IDs

ADR-0015 Declaring, On delete and The batches, slice 1

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0015 Declaring | [ADR-0015 Declaring](../../../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md#declaring) | `kvstore/src/documents.zig` (`OnDelete`, `ensureLink`, the delete path, `applyLinkActions`), `kvstore/src/root.zig` (schema version 4, the store's outbox tenant), `kvstore/src/documents_test.zig`. | The migration from schema version 3 keeps existing links; declaring `nullify` and `cascade`; a declaration that lets a cascade reach a `restrict` target is refused, directly and through a chain; a delete enqueues one event with its id and payload, in the delete's transaction (a rolled-back delete enqueues nothing); no event without such links; without an outbox tenant the delete fails; a batch nullifies string and array fields and cascades deletes, bounded, records the changes, and reports whether more remain; a cascaded delete enqueues its own event; a batch whose target exists again does nothing; a repeated batch writes nothing. | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `OnDelete.nullify` and `.cascade`; `document_links` rebuilt as schema version 4.
- `error.LinkConflict` from `ensureLink`.
- The outbox event in the delete path; `error.LinkActionsUnavailable` without an outbox tenant.
- `applyLinkActions(tx, collection, id, limit, limits)`: one batch, returning the count and whether more remain.

### Excluded

- The relay, HTTP and functions (link-actions-relay).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: kvstore 33 tests, functions 114 and 14 CLI tests, host CI exit 0 twice in a row (an earlier run had one failure in the cron worker test, a timing count unrelated to documents, which did not repeat). Checked:<br>- schema version 4 keeps version 3's links and accepts the new rules; a database without the links table migrates through both versions;<br>- a cascade reaching a `restrict` target is refused in either order of declaration and through a chain, and the refusal changes nothing; `nullify` may meet `restrict`;<br>- without an outbox tenant a delete that needs an event is refused and the document stays; a rolled-back delete and a delete without such links enqueue nothing; a delete enqueues `on-delete:<seq>` with its destination, type, aggregate and payload;<br>- batches of 2 over 3 referring documents: the first enqueues part 1, the second finishes; arrays lose every copy of the id and keep other values with their JSON types, a string field becomes null, a dotted field works; each write is a new version with a change row; a repeated batch writes nothing;<br>- cascade deletes the referring documents, a cascaded delete enqueues its own event, and its batch deletes the next level; a target created again stops the work. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0015](../../../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md#the-batches).

## Slice sizing

Medium: store code and tests.
