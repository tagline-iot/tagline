# ADR-002: Shared SQLite Key-Value Storage Engine for Zig, LoRaWAN, MQTT, and QuickJS

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Context](#context)
- [Decision](#decision)
- [Consequences](#consequences)
- [Implementation slices](#implementation-slices)
- [Open validation](#open-validation)

</details>
<!-- docs-nav:end -->

- Status: Proposed
- Date: 2026-11-09
- Target: Zig 0.17 (verify against the selected compiler build)

## Context

LoRaWAN and MQTT need reusable embedded persistence for protocol state, while
QuickJS scripts need authorized persistent collections without direct SQLite
access. The storage layer must be binary-safe, transactional, tenant-scoped,
bounded, and safe to integrate with libuv without blocking its event loop.

## Decision

Implement `zig-kvstore` in three layers:

1. A core SQLite library using prepared statements, migrations, CRUD, scans,
   transactions, CAS, and atomic counters.
2. An asynchronous adapter with a dedicated SQLite worker, bounded queue, and
   host-loop completion delivery.
3. A capability-scoped QuickJS adapter exposing Promise-based collections.

The core remains independent of libuv, QuickJS, LoRaWAN, and MQTT. Separate
database files are the default. Protocol permissions are never implicitly
shared, and QuickJS never receives arbitrary SQL or SQLite handles.

SQLite uses WAL, `synchronous=FULL` for critical state, foreign keys, and a
busy timeout. The schema stores binary keys and values, versions, expirations,
and update timestamps in a `WITHOUT ROWID` table. Expired data is filtered at
read time and removed in bounded batches.

LoRaWAN counters/session state and MQTT retained/session/QoS state remain in
their domain layers; the generic store supplies durable atomic primitives but
does not decide protocol semantics. Replication is out of scope for v1.

## Consequences

This provides one transactional persistence implementation for both
applications and avoids an external database service. It also introduces a
single-writer throughput limit, worker/Promise lifecycle complexity, explicit
tenant capability enforcement, and a generic schema that will not replace
domain-specific relational tables where indexed queries justify them.

## Implementation slices

The implementation is intentionally staged in `docs/implementation/SLICES.md`.
S01–S04 establish the synchronous core before QuickJS or protocol adapters;
S05–S08 add bounded asynchronous and capability-scoped access; S09 integrates
protocol state; S10 verifies recovery and performance. Production readiness is
not claimed until crash/restart, authorization, and protocol recovery tests
pass.

## Open validation

- Validate the exact Zig 0.17 compiler build and SQLite FFI syntax during S01.
- Benchmark the single-writer design before considering read pools or a
  different backend.
- Document supported backup/checkpoint and crash-recovery behavior from S10.
