# Add fenced ownership and isolated OTAA join

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** A bounded tenant/gateway/device actor flow that dispatches messages to one active owner, reconstructs committed state after failure, rejects stale owners, and processes OTAA through an isolated join-service boundary.

**Blocked by:** z3-tenant-repositories

## Acceptance criteria

- [ ] A join request fixture produces the correct committed session and Join-Accept handoff, including tenant identity, activation identity, nonce state, and durable event effects.
- [ ] Repeated delivery of the same join request is idempotent; nonce replay, invalid ownership, invalid tenant, stale owner, and malformed requests are rejected without advancing durable security state.
- [ ] Actor admission is bounded and reports overload deterministically; actor identity, incarnation, fencing, restart, passivation, activation, drain, and quarantine behavior are observable in tests.
- [ ] After actor failure or process restart, the owner reloads committed state and cannot commit from a stale incarnation.
- [ ] Root keys remain inside the isolated join-service OS boundary and are absent from logs, generic actor messages, crash output, and main application records.
- [ ] Lua and Zig join/actor fixture outcomes match, with timing or lifecycle deviations explicitly recorded.

## Out of scope

Complete Semtech ingress, authenticated uplinks, downlink scheduling, connector delivery, management API, deployment packaging, and cutover.
