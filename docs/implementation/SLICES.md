# zig-kvstore implementation slices

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md)
<!-- docs-nav:end -->

These slices implement [ADR-002](../adr/0002-sqlite-kvstore.md) in dependency
order. A later slice starts only after its predecessor passes the slicer loop.

- kvstore-scaffold: Create a standalone Zig package, build files, SQLite dependency, and public exports [ADR-002 §14, S01]
- kvstore-sqlite-lifecycle: Implement SQLite open/close, pragmas, migrations, and stable error mapping [ADR-002 §5, §12, S02] (after: kvstore-scaffold)
- kvstore-crud: Implement binary-safe get, put, delete, exists, and explicit allocator ownership [ADR-002 §4, §6, S03] (after: kvstore-sqlite-lifecycle)
- kvstore-atomic-ops: Implement batches, CAS, versioning, atomic increments, rollback, and concurrency tests [ADR-002 §6, S04] (after: kvstore-crud)
- kvstore-scans-ttl: Implement bounded binary-prefix scans, cursors, expiry filtering, and cleanup [ADR-002 §8, S05] (after: kvstore-atomic-ops)
- kvstore-async-worker: Implement the bounded storage worker, ownership rules, lifecycle, and libuv completion delivery [ADR-002 §3, §6, S06] (after: kvstore-scans-ttl)
- kvstore-quickjs: Implement capability-scoped QuickJS collections, Promises, JSON/bytes conversion, and GC-safe lifecycle [ADR-002 §7, S07] (after: kvstore-async-worker)
- kvstore-isolation: Implement tenant/collection capabilities, quotas, queue-memory limits, and denial tests [ADR-002 §10, S08] (after: kvstore-quickjs)
- kvstore-protocol-adapters: Integrate durable LoRaWAN counters/sessions and MQTT retained/session/QoS persistence [ADR-002 §9, S09] (after: kvstore-isolation)
- kvstore-recovery-benchmark: Add crash/restart and WAL recovery tests plus documented throughput and latency benchmarks [ADR-002 §16, §17, S10] (after: kvstore-protocol-adapters)
