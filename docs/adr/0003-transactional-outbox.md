# ADR-003: Transactional Outbox for Zig Key-Value Storage

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Decision](#decision)
- [Storage model](#storage-model)
- [Public boundary](#public-boundary)
- [Implementation slices](#implementation-slices)

</details>
<!-- docs-nav:end -->

- Status: Proposed
- Scope: Shared SQLite-backed KV storage for Zig MQTT and LoRaWAN applications
  with optional QuickJS bindings

## Decision

Implement an embedded transactional outbox in the same SQLite database and
transaction as the business KV mutation. A committed transaction contains both
the durable state change and its event; a separate Zig relay publishes committed
events asynchronously through transport adapters.

The outbox provides at-least-once delivery. Each event has a stable
`event_id`; consumers must deduplicate or apply events idempotently. Relay
claims use short leases and unique fencing tokens. Network I/O never occurs
while a SQLite write transaction is open, and blocking SQLite work remains off
the libuv event-loop thread.

QuickJS may enqueue authorized events through a host-controlled API, but never
receives SQL or bypasses transaction, tenant, destination, size, or quota
checks. Transactions must use the same SQLite connection as KV writes; cross-
database and external-service atomicity are explicitly out of scope.

## Storage model

Add a dedicated `outbox` table with event identity, destination, event type,
aggregate identity, binary payload, pending/processing/delivered/dead state,
attempt count, availability time, creation time, lease expiry/token, delivery
time, and diagnostic error. Index ready events by availability/creation/id and
expired leases by lease time. Use WAL, a documented `synchronous` policy, and
bounded batches.

Relay flow: recover expired leases, claim a small ready batch in a short
`BEGIN IMMEDIATE` transaction, publish outside the transaction, then conditionally
mark delivery or retry/dead-letter using both `event_id` and `lease_token`.
Retries preserve event identity and use bounded exponential backoff with
jitter. Delivered retention, dead-letter replay, metrics, backpressure, and
per-aggregate ordering are explicit operational policies rather than hidden
exactly-once guarantees.

## Public boundary

Expose transaction ownership explicitly: KV writes and `enqueue` share one
transaction object, with commit/rollback lifecycle and owned/copying payload
buffers. Do not hold a SQLite transaction across arbitrary asynchronous
JavaScript awaits; use bounded staged commands or a synchronous host callback.

## Implementation slices

The dependency-ordered slices are recorded in
[SLICES.md](../implementation/SLICES.md): schema, transaction API, claims,
transport adapters, libuv wakeups, retries/operations, QuickJS bridge, fault
tests, and load tests. Production readiness requires restart, stale-lease,
duplicate-delivery, backpressure, and event-loop responsiveness evidence.
