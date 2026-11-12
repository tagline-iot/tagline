# Establish Zig runtime and durable storage contracts

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** A Pigeon-ready Zig application shell with bounded actor lifecycle, configuration and logging, typed versioned SQLite KV persistence, indexed repository primitives, migrations, same-connection transactional outbox support, restart recovery, and explicit resource limits, without accepting Pigeon traffic.

**Blocked by:** z0-baseline-fixtures

## Acceptance criteria

- [ ] Host build and focused tests pass for runtime lifecycle, shutdown, bounded mailbox/admission behavior, allocation ownership, and failure cleanup.
- [ ] Typed KV records use namespaced keys, tenant identity, explicit envelope, kind, kv format, schema version, and revision semantics; malformed, unknown, mismatched, or unsupported records fail closed.
- [ ] Fresh, upgraded, rollback, reopen, CAS conflict, duplicate-key, stale-index, busy/full-storage, and transaction-failure tests pass.
- [ ] A business mutation and its outbox event commit or roll back atomically on one SQLite connection, preserving stable event identity and payload bytes.
- [ ] Outbox claim, lease, acknowledgement, retry/dead-letter, retention, backpressure, and recovery contracts are either implemented to the accepted foundation capability or explicitly deferred with parity-ledger deviations.
- [ ] Actor mailboxes, admission queues, decoded records, transactions, and outbox batches have measured bounds; shutdown leaves no live worker or locked database.
- [ ] No Semtech, LoRaWAN, or management traffic is accepted by the shell.

## Out of scope

Pigeon protocol behavior, tenant/device/session repositories, join processing, radio scheduling, management endpoints, deployment packaging, and production cutover.
