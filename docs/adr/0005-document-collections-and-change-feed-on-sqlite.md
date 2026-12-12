# ADR-0005: Document collections and change feed on SQLite

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Context](#context)
- [Decision](#decision)
- [Consequences](#consequences)
- [Implementation status](#implementation-status)

</details>
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-12  
## Context

LoRaWAN network-server work has moved to a separate OCaml implementation.
Tagline keeps its reusable parts: the SQLite key-value store (ADR-0002), the
transactional outbox and relay (ADR-0003), the capability-scoped QuickJS
bindings, and the libuv HTTP server. The proposed direction is a self-hosted,
single-binary backend in the style of Firebase or PocketBase, aimed at small
web apps and at IoT/edge deployments next to the OCaml network server.

Such a backend needs three things the key-value store does not provide:

- **Structured documents with queries.** `kvstore_entries` holds opaque
  binary values. Its prefix scan uses `substr(key, ...)`, which SQLite cannot
  serve from the primary-key index, and nothing filters or sorts by value.
- **A record of what changed.** Realtime listeners must resume after a
  disconnect without missing or reordering changes. Function triggers must not
  lose a write if the process stops after commit.
- **One transaction boundary.** A document write, its change record, KV
  updates, and outbox events must commit or roll back together, as ADR-0003
  already requires for KV writes and events.

Facts this design relies on:

- The pinned SQLite amalgamation is 3.53.4. JSONB storage and the JSON
  functions (`json_extract`, `json_patch`, `->>`) are available; JSONB needs
  3.45 or later.
- SQLite allows one writer at a time per database file. Commit order is
  therefore a total order, and a sequence number assigned inside the write
  transaction is visible to readers in commit order with no gaps.
- ADR-0002 defaults to one database file per tenant. Every tenant has its own
  writer, its own sequence, and nothing is shared between tenants.

## Decision

We will add **document collections** and a **change feed** to the kvstore
package, as a module beside the KV API that uses the same `Store` connection
and the same `Transaction`. Documents do not reuse `kvstore_entries`.

### Documents

```sql
CREATE TABLE documents (
  collection    TEXT    NOT NULL,
  id            TEXT    NOT NULL,
  data          BLOB    NOT NULL,   -- JSONB; top level must be an object
  version       INTEGER NOT NULL,   -- 1 on create, +1 on every write
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY (collection, id)
) WITHOUT ROWID;
```

- Collection names and document ids are bounded, non-empty UTF-8 without NUL.
  Document bodies are bounded in size and must be a JSON object.
- The write operations are `create` (fails if the document exists), `set`
  (full replace or insert), `update` (RFC 7396 merge patch via `json_patch`;
  fails if the document is missing), and `delete`. Each accepts an optional
  expected `version` and fails with a conflict if it does not match. This is
  compare-and-swap, as in the KV API.
- Reads are `get(collection, id)` and `query(collection, spec)`.

### Queries

Callers never send SQL. A query spec is:

- **filters**: `field op value`, joined with AND. `op` is one of
  `== != < <= > >= in`. Fields are dotted paths checked against
  `[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*` and turned into `$.a.b` JSON paths.
  Values are always bound as parameters.
- **order**: at most one field plus `id` as a tiebreaker, ascending or
  descending.
- **limit** (bounded) and an opaque **cursor** for keyset pagination on
  `(order value, id)`. There is no OFFSET pagination.

Each collection can declare indexed fields. The store creates partial
expression indexes for them, such as
`CREATE INDEX … ON documents(json_extract(data, '$.f')) WHERE collection = 'c'`.
The query builder emits exactly the same expression so that SQLite uses the
index. Queries on fields without an index are allowed, but a scanned-row limit
bounds them; a query that exceeds it fails instead of running long. A
deployment can require indexes for every queried field.

### Change feed

```sql
CREATE TABLE changes (
  seq          INTEGER PRIMARY KEY AUTOINCREMENT,
  collection   TEXT    NOT NULL,
  id           TEXT    NOT NULL,
  op           TEXT    NOT NULL CHECK (op IN ('create', 'update', 'delete')),
  version      INTEGER NOT NULL,
  data         BLOB,              -- JSONB post-image; NULL for delete
  committed_at_ms INTEGER NOT NULL
);
CREATE TABLE change_cursors (
  consumer TEXT PRIMARY KEY,
  seq      INTEGER NOT NULL
) WITHOUT ROWID;
```

- Every document write inserts one `changes` row in the same transaction. No
  public API writes a document without its change row.
- `seq` is the order of the feed. `AUTOINCREMENT` keeps sequence numbers from
  being reused after old rows are pruned.
- Each row carries the post-image, so a listener gets the new state without a
  second read that could observe a later write.
- Readers call `changesSince(seq, limit)`. If `seq` is older than the oldest
  retained row, the call returns `error.ChangeFeedTruncated`, and the client
  must reload a snapshot and resume from the current head.
- Retention is bounded by age and by row count. Pruning never removes a row
  newer than the lowest cursor in `change_cursors`, so durable consumers such as
  function triggers do not lose changes. A consumer that falls behind a hard
  limit is reported, not waited for forever.

### Relationship to the KV store and the outbox

- **KV** stays the store for opaque values: counters, sessions, caches, and
  protocol state.
- The **change feed** records what happened. Many readers pull it, each with
  its own cursor, and it has no delivery state.
- The **outbox** records work to deliver. Each event has one destination,
  leases, retries, and dead-lettering. A trigger that calls an external
  system enqueues an outbox event; it does not read the change feed directly.

### QuickJS

Scripts get document access through a capability object like the existing
collection binding: one tenant, an allowed set of collections, and quotas.
Scripts build query specs, never SQL. Document writes inside a script
transaction share it with KV writes and `outbox.enqueue`.

### Out of scope

The realtime transport (SSE or WebSocket), authentication, security rules,
the client SDK, offline sync and conflict merging, multi-node replication,
joins, OR across fields, aggregates, and full-text search. Realtime transport
and security rules each get their own ADR.

## Consequences

- **Easier.** Listeners can resume from a sequence number without missing
  changes. Triggers are durable because a committed write always has its
  change row. Documents, KV, and outbox events share one transaction.
  Snapshot-then-subscribe is a single read of the current `seq` and the
  documents.
- **Harder.** Every write costs at least two rows, and the post-image doubles
  the stored bytes until pruning. Throughput is limited to one writer per
  tenant database. Expression indexes only work if the query builder emits the
  same text as the index definition; a test must pin that. JSON paths limit
  field names to the checked character set.
- **Revisit** when change-feed storage dominates the database size (store
  diffs, or drop post-images for large documents), when users need OR queries
  or aggregates, when one tenant outgrows a single writer, or if
  multi-node deployment becomes a goal.
- **Before implementation:** fix the `OutboxEvent.tenant_id` breakage in the
  kvstore tests and the QuickJS adapter, and add memory, stack, and
  interrupt limits to the QuickJS runtime.

Suggested slices, in order: schema and migrations; document CRUD with
versions; the change feed with retention and cursors; the query builder with
declared indexes; the QuickJS document capability; and an HTTP REST surface.

## Implementation status

Implemented in `kvstore/src/documents.zig` as kvstore internal schema
version 2, with tests in `kvstore/src/documents_test.zig`. Where the build
differs from, or adds to, the text above:

- Tables also include `change_feed_state` (the highest pruned sequence, so
  truncation is detected after every row is gone) and `document_indexes`
  (declared indexes).
- An index is `docidx:<collection>:<field>`. Declaring one runs
  `ANALYZE documents`: without statistics, SQLite does not choose a partial
  expression index for range or order queries, only for equality. A test
  pins the query plan. `optimize()` runs `PRAGMA optimize`.
- The scan bound is a SQLite progress-handler budget (`max_query_steps`,
  50 M VM steps), which fails with `error.QueryTooExpensive`.
  `require_indexes` gives `error.IndexRequired`.
- Cursors are base64url JSON bound to the query's order field and
  direction. NULL and missing fields sort first ascending and last
  descending.
- `delete` of a missing document is a no-op returning null, unless a
  version is expected (then `error.NotFound`).
- A JSON parse of the query spec, `parseQuery`, accepts
  `{"where": [[field, op, value]], "orderBy": field | [field, "asc"|"desc"], "limit": n, "cursor": c}`.
- `prune(store, retention, now)` implements the retention rules and reports
  lagging consumers. Its defaults are: 7 days, 100 000 rows, a hard limit of
  1 000 000 rows, and 10 000 rows deleted per call.

The application exposes documents through the functions runtime
(`tagline:data` `db`) and an HTTP data API, and feeds the change feed to
`document` triggers. ADR-0006's implementation status describes both.
