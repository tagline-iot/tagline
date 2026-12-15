# Implementation slice: doc-refs-include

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

Resolve references in `get` and `query` with `include`: one host call returns the documents and, beside them, the documents their id fields name.

## Requirement IDs

ADR-0014 Include, slice 2

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0014 Include | [ADR-0014 Include](../../../adr/0014-document-references-between-collections.md#include) | `kvstore/src/documents.zig` (`Query.include`, `parseQuery`, the resolver), `kvstore/src/documents_test.zig`; `functions/src/runtime.zig`, `functions/src/host.zig` and the other hosts (grant checks per `from` collection); `src/app/http/impl/data_handler.zig`, `src/app/http/api_metadata.zig`. | kvstore: a string id field and an array of ids; ids shared by several parents read once; dangling, non-string and invalid ids skipped; more than 4 includes or 1,000 ids refused with a resource error; the page and its references read in one snapshot (a write between them on another connection is not seen); stored documents unchanged in shape and version; the query plan of the batch read uses the primary key. Functions: `include` on `db.get` and `db.query`, `permission-denied` when the `from` collection is not readable, before anything is read; through the sandbox. Host: `include` in the query and batch-get bodies and `?include=field:collection` on `GET`. | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `include: [{field, from}]` in the query spec and in `get` options; `field` checked as a filter field; at most 4 entries, one level.
- The resolver: after the page is read, collect string ids per `from` collection, read them with `getMany` batches inside one read transaction with the page, and return `included: {collection: {id: document}}`.
- Results keep documents as stored; nothing is merged into `data`.
- Grant checks for every `from` collection before the query runs, in each host.
- The HTTP query, batch-get and get endpoints accept `include`.

### Excluded

- Declared links: an `include` naming only `field` (slice 3).
- Nested includes, joins, filtering or ordering by included fields.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: kvstore 27 tests, functions 113 and 14 CLI tests, host CI exit 0. Checked:<br>- the store: a string id field, an array of ids and a nested field; an id named by several documents included once; dangling, non-string and invalid ids skipped; the page unchanged; no `included` without includes; `get` and batch reads with includes; ids read in several batches; bad include lists, more than 4 entries and too many ids refused; the read transaction ends (a write after it succeeds), and inside a transaction the references see its writes;<br>- functions: `include` on `db.query`, `db.get` and `tx.db.get`, one host call each; `permission-denied` for an included collection without the read grant, also on `db.get`; `invalid-argument` for a bad list; through the sandbox;<br>- HTTP: `?include=` (percent-encoded too) on `GET`, `include` in the query and batch-get bodies, 400 for a bad list or collection; on a running server, the three endpoints and a deployed function that reads posts with their authors and tags in one query.<br>Not tested: a write from another connection between the page and its references. The read transaction gives that snapshot, but there is no hook to interleave a write inside the call. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`
- Starts after: `doc-refs-get-many`.

## Failure, restart, and resource cases

- See [ADR-0014 Consequences](../../../adr/0014-document-references-between-collections.md#consequences).

## Slice sizing

Medium: the resolver and its bounds in the store, grant checks in the hosts, and the HTTP parameter.
