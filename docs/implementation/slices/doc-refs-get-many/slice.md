# Implementation slice: doc-refs-get-many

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

Read many documents of a collection by id in one call: `getMany` in the store, `db.getMany` in functions, and a batch-get HTTP endpoint.

## Requirement IDs

ADR-0014 Batch get, slice 1

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0014 Batch get | [ADR-0014 Batch get](../../../adr/0014-document-references-between-collections.md#batch-get) | `kvstore/src/documents.zig`, `kvstore/src/documents_test.zig`; `functions/src/host.zig`, `functions/src/runtime.zig` (`db` wrapper, `tx.db`), `functions/src/sandbox/{protocol,child,supervisor}.zig`, `functions/src/trace_host.zig`, `functions/src/local.zig`; `src/app/http/impl/data_handler.zig`, `src/app/http/routes.zig`, `src/app/http/api_metadata.zig`. | kvstore: order follows the ids, duplicates are read once, missing ids give null, invalid ids and more than 100 ids are refused, one statement per call. Functions: `db.getMany` and `tx.db.getMany` with and without the read grant, inside a transaction seeing its own writes, through the sandbox (process isolation) and in `--trace` output. Host: `POST /api/batch-get/:tenant/:collection` answers, 403 without access, 400 for a bad body, listed in `/openapi.json`. | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `documents.getMany(store, allocator, collection, ids, limits)`: one `SELECT ... WHERE collection = ? AND id IN (...)`, at most `Limits.max_batch_ids` (100) ids, deduplicated; the result follows the order of the ids, with null for a missing one.
- A `doc_get_many` host call (host vtable, sandbox protocol op, trace host, local host) and `db.getMany(collection, ids)` / `tx.db.getMany` in `tagline:data`; the read grant on the collection is checked as for `db.get`.
- `POST /api/batch-get/:tenant/:collection` with `{"ids": [...]}`, answering `{"documents": [doc | null, ...]}`, in `routes.zig` and `api_metadata.zig`.
- Host-call counts and timings (ADR-0012) count one call per `getMany`.

### Excluded

- `include` (slice 2).
- Ids across collections in one call.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: kvstore 25 tests, functions 112 and 14 CLI tests, host CI exit 0. Checked:<br>- the store reads a batch in the order of the ids, null for a missing id or one in another collection, an id given twice at both places, with one primary-key search; bad names, bad ids and more than 100 ids are refused;<br>- `db.getMany` and `tx.db.getMany`: one host call each, `permission-denied` without the read grant, `TypeError` for ids that are not an array, `invalid-argument` for bad ids, `resource-exhausted` for 101 ids, and a transaction seeing its own write;<br>- `db.getMany` through the sandbox (process isolation);<br>- `POST /api/batch-get/:tenant/:collection`: order and nulls, an empty list, 400 for a bad body, bad ids and 101 ids, 404 for a missing tenant; on a running server, 401 without credentials and the path in `/openapi.json`. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0014 Consequences](../../../adr/0014-document-references-between-collections.md#consequences).

## Slice sizing

Small to medium: one store function and one host call carried through the four host implementations.
