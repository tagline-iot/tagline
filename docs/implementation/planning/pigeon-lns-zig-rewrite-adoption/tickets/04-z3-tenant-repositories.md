# Implement tenant-scoped durable domain resolution

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** Typed, tenant-isolated repositories for tenants, gateways, devices, sessions, users, provisioning, idempotency, and named atomic transitions over the Z1 storage contracts.

**Blocked by:** z2-protocol-crypto-parity

## Acceptance criteria

- [ ] Two-tenant fixtures with colliding DevAddr values resolve only within the requesting tenant and cannot cross-read, cross-update, or cross-enqueue events.
- [ ] Typed record codecs validate required fields, lengths, enums, ranges, identity agreement, tenant ownership, and cross-field invariants before reads influence security or routing.
- [ ] Indexed DevEUI/JoinEUI, DevAddr-plus-tenant, user, gateway, and session lookups enforce uniqueness and remain consistent after insert, update, delete, migration, and stale-index repair.
- [ ] Duplicate commands with the same tenant and idempotency identity return the persisted outcome without duplicating logical effects or outbox events.
- [ ] Atomic transitions cover expected-revision checks, counter/session changes, idempotency state, indexes, and required outbox events in one transaction.
- [ ] Fresh and prior-version fixtures migrate deterministically; injected transaction failure, rollback, busy/full storage, and restart tests preserve security-sensitive state.
- [ ] Repository APIs do not expose ad hoc SQL, SQLite C types, untyped domain blobs, or unscoped lookup methods.

## Out of scope

Actor ownership, OTAA cryptographic processing, live packet ingress, RX scheduling, management HTTP routes, and connector delivery.
