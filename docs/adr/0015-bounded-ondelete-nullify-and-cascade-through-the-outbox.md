# ADR-0015: Bounded onDelete nullify and cascade through the outbox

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

[ADR-0014](0014-document-references-between-collections.md) added declared
links with two delete rules: `ignore` and `restrict`. It left out rules
that write, `nullify` and `cascade`, because one delete would start an
unbounded number of writes in one transaction. Its Revisit list names the
outbox as the way to bound them.

Facts that shape the design:

- A tenant's documents, change feed and outbox share one SQLite database
  (`TenantRuntime`, ADR-0003, ADR-0005). A delete can enqueue an outbox
  event in its own transaction, so the follow-up work is recorded exactly
  when the delete commits, and never without it.
- Each tenant has a relay thread that claims outbox events with leases,
  retries them with backoff and dead-letters them after `max_attempts`. It
  routes by destination: `function:` and `stream:` today.
- The `restrict` check reads the referring documents by the field's index
  (string fields) or within the query step budget (array fields).
- Writes are versioned and recorded in the change feed, which document
  triggers follow.
- The store is also opened without a relay: by `tagline-fn run --data` and
  by debug runs on a snapshot.

## Decision

We will add `onDelete: "nullify"` and `onDelete: "cascade"`, carried out
**after** the delete, in **bounded batches**, by the tenant's relay from an
outbox event that the delete enqueues in its own transaction.

### Declaring

- `PUT /api/links/:tenant/:collection/:field` accepts
  `"onDelete": "nullify" | "cascade"` beside `ignore` and `restrict`.
  In functions, a refused delete for want of an outbox tenant has code
  `failed-precondition`; over HTTP it is 409 `link_actions_unavailable`. The
  `document_links` table is rebuilt with the wider rule check as kvstore
  internal schema version 4.
- A declaration is refused (`error.LinkConflict`, HTTP 409
  `link_conflict`) when it would let a cascade reach a collection that a
  `restrict` link protects. The collections a cascade can delete from are
  the sources of `cascade` links, and then the sources of `cascade` links
  into those, and so on; none of them may be the target of a `restrict`
  link. The check is on the declared links, not the data, so it is
  conservative and bounded by the number of links. A batch therefore never
  meets a `restrict` refusal.

### On delete

- When a document is deleted from a collection that is the target of a
  `nullify` or `cascade` link, the delete's transaction enqueues one outbox
  event:
  - destination `links:on-delete`, event type `on-delete`;
  - event id `on-delete:<seq>`, from the delete's change row, so it is
    unique and stable;
  - aggregate id `<collection>/<id>`; payload
    `{"collection", "id", "seq"}`.
  - the `links:` prefix is reserved: a function cannot be granted publish
    to it, and a stored grant is refused when it publishes, since the
    handler changes documents without checking the publisher's grants.
- The delete itself returns as before. References to the deleted document
  dangle until the batches have run; `include` already treats a missing
  document as absent.
- The store enqueues only when it is told its tenant (the outbox's
  `tenant_id`). The tenant runtime tells its own store, and the worker pool
  tells the store it opens for each invocation, so deletes through HTTP,
  triggers and functions all queue the work. A store without one, as in
  `tagline-fn run --data`, refuses such a delete with
  `error.LinkActionsUnavailable` (`failed-precondition`), rather than
  queueing work that nothing runs.

### The batches

- The relay delivers `links:on-delete` events to a handler in the tenant
  runtime, in Zig, not a function. It uses a store of its own on the
  tenant database, opened on the relay thread, because a store is used by
  one thread. One delivery is one batch (`link_batch`, 100 writes), in one
  transaction:
  1. If a document with the deleted id exists again, the event does
     nothing: the references are valid again.
  2. It reads up to 100 referring documents, over all `nullify` and
     `cascade` links into the collection, as the `restrict` check finds
     them (index for string fields, the query step budget for arrays).
  3. `nullify` sets a string field to `null` and removes the id from an
     array field. `cascade` deletes the referring document through the
     ordinary delete path, which enqueues its own event when its
     collection is a target in turn.
  4. Each write is versioned and recorded in the change feed, so document
     triggers see it.
  5. If referring documents remain, the same transaction enqueues the
     next event, `on-delete:<seq>:<n>`.
- The work shrinks with each batch, because the documents it wrote no
  longer refer to the deleted id, so no cursor is kept, and a batch that
  is retried after a crash repeats nothing.
- A batch that fails (a busy database, the step budget) is retried with
  the relay's backoff and dead-lettered after `max_attempts`, as other
  outbox events are. The handler logs each batch as `link_actions` with
  `nullified`, `deleted`, `more` and `recreated`, and a failure as
  `link_actions_failed`.
- Dead batches are listed with `GET /api/link-actions/:tenant` (event id,
  collection, id, part, attempts and last error, oldest 100) and queued
  again with `POST /api/link-actions/:tenant/requeue`, for the events in
  `{"eventIds": [...]}` or, with an empty body, the oldest 100. A queued
  batch starts with a fresh attempt count. Only `links:on-delete` events
  are touched; the relay runs them at once.
- After a delete, the data API wakes the relay, so the first batch runs at
  once rather than at the next scan.
- A document that refers to itself is handled by the same rule: once it is
  nullified or deleted, it no longer refers to the id.

### Out of scope

- A cascade that is all-or-nothing with the delete. The batches commit
  one by one; readers can see a part of the work.
- `setDefault`, and nullifying ids inside arrays of objects.
- Running the batches in `tagline-fn run --data` or a debug run.

## Consequences

- **Easier.** Apps can delete a user and have their sessions removed, or a
  post and have its comments removed, without writing a trigger. Each batch
  is bounded in writes, rows read and time, and the work survives restarts
  because it is in the outbox.
- **Harder.** Deletes become eventually consistent for linked collections:
  references dangle until the batches run, and a large cascade takes many
  relay passes. Link declarations can be refused for combinations of rules
  that might conflict, even when the data would not. Dead-lettered batches
  leave references in place until an operator queues them again.
- **Revisit** if apps need the cascade to be atomic with the delete for
  small fan-outs (a synchronous path below a bound), if the static
  `restrict` check refuses useful link graphs, or if the batch size needs
  to be per link.

## Implementation notes

All three slices are implemented. Function authors start from the
[reference page](../reference/functions-document-references.md#delete-rules)
and the example in `functions/examples/` (`blog.js`, where a deleted tag
leaves the posts and a deleted post takes its comments; deployed with
`deploy.sh references` and checked with `blog-smoke.sh`).

- Not tested: a failing batch retried, since no fault can be injected
  into the relay's store. The retry is the relay's, as for other outbox
  events.
- Readers can see part of a cascade or nullify done, and references that
  dangle until it has run; the reference page says so.

## Slices

In order ([implementation slices](../implementation/SLICES.md#link-actions-adr-0015)):

1. [link-actions-store](../implementation/slices/link-actions-store/slice.md):
   the rules, the schema migration, the conflict check, the enqueue on
   delete, and one batch, in kvstore.
2. [link-actions-relay](../implementation/slices/link-actions-relay/slice.md):
   the tenant runtime runs the batches from the outbox; HTTP and functions
   accept the rules.
3. [link-actions-docs](../implementation/slices/link-actions-docs/slice.md):
   the reference page and the example.
