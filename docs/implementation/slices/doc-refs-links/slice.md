# Implementation slice: doc-refs-links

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

Declared links between collections, with `onDelete: restrict` delete protection enforced in the store's write path.

## Requirement IDs

ADR-0014 Declared links and delete protection, slice 3

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0014 Declared links and delete protection | [ADR-0014 Declared links and delete protection](../../../adr/0014-document-references-between-collections.md#declared-links-and-delete-protection) | `kvstore/src/documents.zig` (`document_links`, `ensureLink`, `dropLink`, `listLinks`, the delete check in `writeIn`), the kvstore schema migration, `kvstore/src/documents_test.zig`; `functions/src/runtime.zig` (error code mapping); `src/app/http/impl/data_handler.zig`, `src/app/http/routes.zig`, `src/app/http/api_metadata.zig`. | kvstore: the migration from the current schema version on an existing database; declaring a link declares the field's index; deleting a referenced target fails with the referencing collection and field named, also inside a transaction with other writes, which roll back; a delete succeeds once no document refers to it; array fields are checked; `ignore` links do not block; `include` with only `field` uses the declared target; the delete check's plan uses the index. Functions: the error has code `failed-precondition`. Host: `PUT`, `GET` and `DELETE /api/links/:tenant/:collection[/:field]`, 400 for an unknown target collection name or rule, in `/openapi.json`. | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- Table `document_links (collection, field, target, on_delete)` in a kvstore schema migration.
- `ensureLink`, `dropLink` and `listLinks`; `ensureLink` declares the index on the field.
- In `writeIn`, a delete in a target collection with a `restrict` link checks for referencing documents (string or array fields) with the index, and fails with a new `error.Referenced`.
- `include` entries may omit `from` when the field has a declared link.
- The `/api/links/...` endpoints.

### Excluded

- `nullify` and `cascade`.
- Checking on create or update that a reference exists.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: kvstore 30 tests, functions 114 and 14 CLI tests, host CI exit 0. Checked:<br>- the store: links listed by field, declaring one declares the index, a delete refused through a string field and through an array field, an `ignore` link not blocking, `referencedBy` naming the referring document; inside a transaction the refusal keeps the transaction, and removing the references lets the delete through; a document referring to itself can be deleted; the string check's plan uses the index; dropping a link and changing its rule; a bad target refused; an include without `from` filled from the link, `UnknownLink` without one; a database without the links table migrated when opened;<br>- functions: `failed-precondition` for a refused delete, also inside `transaction()`, which goes on; an include without `from`; `invalid-argument` for an unknown link;<br>- HTTP: declare, list, change and remove links, 400 for a bad rule or target, 409 `referenced` naming the referring document, `?include=field` through a link, 400 `unknown_link`; on a running server whose database was created before links, the same, and a deployed function's refused delete. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`
- Starts after: `doc-refs-include`.

## Failure, restart, and resource cases

- See [ADR-0014 Consequences](../../../adr/0014-document-references-between-collections.md#consequences).

## Slice sizing

Medium: a migration, the write-path check and its tests, and three endpoints.
