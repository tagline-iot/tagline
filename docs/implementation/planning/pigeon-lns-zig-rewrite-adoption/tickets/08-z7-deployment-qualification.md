# Qualify targets, recovery, and operations

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** A packaged Zig service, SQLite storage, and isolated join component with health/readiness, upgrade, backup, recovery, resource, latency, and deadline evidence for every supported target.

**Blocked by:** z6-management-connectors

## Acceptance criteria

- [ ] Each supported target has a reproducible build, package or image, configuration contract, startup/shutdown behavior, and documented dependency versions.
- [ ] Health and readiness distinguish healthy, degraded, storage-incompatible, join-boundary-unavailable, overloaded, and recovering states.
- [ ] Upgrade, backup, restore, crash, restart, power-loss simulation, disk-full, busy/locked database, network failure, and corrupted/unsupported-record scenarios have tested recovery outcomes.
- [ ] Measured mailbox, admission, memory, storage, queue-depth, transaction-duration, connector-latency, and radio-path resource bounds remain within agreed limits.
- [ ] RX1 and join-accept deadline budgets are measured on each feasible target, including SQLite contention and connector stalls.
- [ ] Physical boot and gateway qualification are completed where hardware is available; unavailable hardware is explicitly listed as an unresolved gate rather than marked passed.
- [ ] Operational procedures can detect and preserve tenant isolation, durable state, outbox identity, and root-key boundary violations.

## Out of scope

Changing application semantics, adding new protocol features, dual-writer operation, final cutover, or rollback rehearsal.
