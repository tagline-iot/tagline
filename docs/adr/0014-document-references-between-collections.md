# ADR-0014: Document references between collections

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Context](#context)
- [Decision](#decision)
- [Consequences](#consequences)
- [Implementation notes](#implementation-notes)
- [Slices](#slices)

</details>
<!-- docs-nav:end -->

**Status:** Accepted  
**Date:** 2026-12-15  
## Context

ADR-0005 keeps documents as JSON objects keyed by `(collection, id)` in one
`documents` table per tenant database, and lists joins as out of scope.
Functions read documents through `db` in `tagline:data`. An app with
related data, such as posts and their authors or orders and their products,
has three ways to model it:

- **Embedding:** the related data lives inside the parent document. This
  needs nothing new, and suits small one-to-one or one-to-few data that is
  read together.
- **Referencing:** the parent stores the other document's id (`authorId`) or
  an array of ids (`tagIds`).
- **Extended reference:** the parent keeps the id and a copy of the few
  fields it shows (`author: {id, name}`).

Referencing is the general case, and it is what the store makes slow today.
A function that shows 50 posts with their authors calls `db.get` once per
post: the N+1 pattern. In this runtime each call is a host call. Under
process isolation (ADR-0007) a host call is a round trip over the sandbox
socket, and every call is counted, timed and traced (ADR-0012). A query
cannot select by id either: filters apply only to fields inside `data`.

Facts the decision relies on:

- SQLite runs in the process. A lookup by primary key is cheap. The cost
  to avoid is one host call per document, not network trips to a database.
- Grants are per collection (`"documents": {"posts": ["read"]}`). Anything
  that reads a second collection must check that collection's grant.
- A query builds SQL from a spec, never from caller SQL. Its keyset cursor
  is bound to one order field. A declared index is a partial expression
  index on `json_extract(data, '$.field')`, which already does what a
  generated column would (ADR-0005 Implementation status).
- Every document write inserts a change row in the same transaction. A
  SQLite trigger that changes documents would write without a change row,
  so integrity rules cannot be SQLite triggers.

## Decision

We will support **references by id**, resolved by the store in **batches**,
and returned **beside** the documents, not merged into them. Server-side
joins are not added.

### Batch get

- `getMany(collection, ids)` reads up to 100 documents by id with one
  statement (`WHERE collection = ? AND id IN (...)`). An id given twice is
  read once and appears at both places. The result follows the order of
  the ids, with `null` for a missing one.
- In functions: `db.getMany(collection, ids)` and `tx.db.getMany` inside a
  transaction. It needs the read grant on the collection. It returns an
  array of documents (`{id, data, version, createdAtMs, updatedAtMs}`, as
  `db.get` returns them) and nulls. Over HTTP:
  `POST /api/batch-get/:tenant/:collection` with `{"ids": [...]}` answers
  `{"docs": [...]}`, beside `POST /api/query/:tenant/:collection`.
- More than 100 ids fail with `resource-exhausted` in functions and 400
  `too_many_ids` over HTTP.

### Include

`get` and `query` accept an `include` list: in the query spec, and as
`db.get(collection, id, { include })`, whose document then has an
`included` property.

```js
const page = await db.query("posts", {
  where: [["published", "==", true]],
  orderBy: ["publishedAt", "desc"],
  limit: 20,
  include: [
    { field: "authorId", from: "users" },
    { field: "tagIds", from: "tags" },
  ],
});
// page.docs: the posts, as stored
// page.included: { users: { "u1": {...} }, tags: { "t1": {...}, "t2": {...} } }
```

- `field` is a field path checked as for filters. It holds a string id or
  an array of string ids. Other values, and ids that are not valid, are
  skipped.
- `from` is the collection the ids name. The caller needs the read grant on
  it. Without it the whole call fails with `permission-denied` before
  anything is read.
- The store reads the page, collects the referenced ids per collection,
  and reads them with `getMany` batches, all in one read transaction, so
  the page and its references are one snapshot. One host call returns
  everything.
- `included` maps collection to id to document, each with its `id`,
  `version` and `data`. Each referenced document appears once however many
  parents name it. A missing (dangling) reference is absent from the map.
  The caller decides what absent means.
- Documents in the page keep the shape and version they have in storage:
  resolving references never rewrites them (no `json_set` merge), so a
  document read with `include` can be written back unchanged.
- Bounds: at most 4 includes per call, one level only (included documents
  are not resolved further), and at most 1,000 referenced ids per call.
  More fails with `resource-exhausted` (HTTP 400 `too_many_ids`), and the
  caller pages with a smaller limit. A list that is not
  `[{field, from}]`, or more than 4 entries, is `invalid-argument`.
- Includes naming the same `from` collection share one group, so
  `{authorId: users}` and `{editorId: users}` give one `included.users`.
- A read that is not inside a transaction is wrapped in a SQLite read
  transaction (`BEGIN` … `COMMIT`), so its snapshot also holds against
  other connections to the tenant database. Inside `transaction()`, the
  references see the transaction's own writes.
- Over HTTP, `POST /api/query/:tenant/:collection` and
  `/api/batch-get/...` accept the same `include` in their body, and
  `GET /api/data/:tenant/:collection/:id` accepts
  `?include=authorId:users,tagIds:tags`.

### Reverse lookups

"The posts of this author" is a query on the referencing field:
`where: [["authorId", "==", id]]`. With an index declared on the field it is
an index lookup. No new mechanism is added. The documentation says to
declare the index.

### Declared links and delete protection

A tenant can declare a link: a field of a collection names documents of a
target collection, with an `onDelete` rule.

```
PUT /api/links/:tenant/posts/authorId  {"target": "users", "onDelete": "restrict"}
```

- Links are listed with `GET /api/links/:tenant/:collection` and removed
  with `DELETE`, as indexes are under `/api/indexes`. Declaring a link
  again changes its target or rule. Removing one keeps the field's index.
  They are stored in a new kvstore table, `document_links` (internal
  schema version 3, added to existing databases when they open).
  Declaring one also declares the index on the field, so the check below
  and reverse lookups use it.
- `onDelete: "restrict"`: deleting a target document that is still
  referenced fails with `error.Referenced`. The check runs inside the
  write, in `writeIn`, so it holds for functions, HTTP and triggers alike.
  In a function the error has code `failed-precondition`, and the
  transaction it was in goes on. Over HTTP it is 409 `referenced`, and the
  answer names the referring collection, document and field
  (`referencedBy`).
- A field holding the id refers to it, and so does an array holding it. A
  document that refers to itself does not block its own delete. The
  string case is a search of the field's index. The array case reads the
  referring collection's documents whose field is an array, within the
  query step budget: a collection too large for it fails the delete with
  `resource-exhausted`. Store ids as strings for large collections.
- `onDelete: "ignore"` (the default) records the link only.
- With a link declared, an include can leave out `from`
  (`{field: "authorId"}`, or `?include=authorId` over HTTP) and the link's
  target is used. Without one, that is `invalid-argument` (HTTP 400
  `unknown_link`).
- The store does not check on create or update that a reference exists.
  Ids may be written before their documents.

### Extended reference

Copying fields into the parent (`author: {id, name}`) needs no new code. The
documentation shows how to keep the copies current with a `document`
trigger on the source collection. The trigger updates the referencing
documents in bounded batches through the change feed.

### Out of scope

- Joins in queries: filtering or ordering by a field of the referenced
  document. Keyset cursors, expression indexes, the per-collection grant
  check and the scan budget all assume one collection per query. An app
  that needs this copies the field into the parent (extended reference).
- Nested includes, and includes inside included documents.
- `onDelete` rules that write: `nullify` and `cascade`. Each delete would
  start an unbounded number of writes and change rows in one transaction.
  [ADR-0015](0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md)
  adds them, run after the delete in bounded batches from the outbox.
- Generated columns on `documents`. Declared expression indexes already
  index JSON fields per collection, without altering the shared table.
- Checking on write that a reference exists.

## Consequences

- **Easier.** A page of documents with its references costs one host call
  and one snapshot, however many references it has, so functions stop
  paying N+1 host calls. Grants work as they do now, one collection at a
  time. Stored documents, versions and cursors keep their meaning, because
  references are returned beside the documents.
- **Harder.** Callers join `docs` and `included` themselves; the
  example and the reference page show the pattern. A query with includes
  holds a read transaction a little longer. `restrict` adds an indexed
  lookup to every delete in a target collection. Bounds can fail a large
  page, so the caller lowers `limit`.
- **Revisit** if apps keep copying fields only to filter or sort by them
  (consider a bounded join on an indexed field), if `nullify` or `cascade`
  is needed and can be bounded (for example through the outbox), or if
  1,000 ids per call proves too few.

## Implementation notes

All four slices are implemented. Function authors start from the
[reference page](../reference/functions-document-references.md) and the
example in `functions/examples/` (`blog.js`, `blog-authors.js`, deployed
with `deploy.sh references` and checked with `blog-smoke.sh`).

- The `restrict` check on an array field is not an index lookup: it reads
  the referring collection's documents whose field is an array, within the
  query step budget (see [Declared links](#declared-links-and-delete-protection)).
- A write from another connection between a page and its references is
  covered by the read transaction but not tested: there is no way to inject
  one mid-call.

## Slices

In order ([implementation slices](../implementation/SLICES.md#document-references-adr-0014)):

1. [doc-refs-get-many](../implementation/slices/doc-refs-get-many/slice.md):
   `getMany`, `db.getMany` and the batch-get endpoint.
2. [doc-refs-include](../implementation/slices/doc-refs-include/slice.md):
   `include` on `get` and `query`.
3. [doc-refs-links](../implementation/slices/doc-refs-links/slice.md):
   declared links and `onDelete: restrict`.
4. [doc-refs-docs](../implementation/slices/doc-refs-docs/slice.md): the
   reference page, the example and the extended-reference pattern.
