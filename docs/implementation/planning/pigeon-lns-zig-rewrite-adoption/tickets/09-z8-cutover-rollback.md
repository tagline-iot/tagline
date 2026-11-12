# Rehearse one-writer cutover and rollback

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** An operator-approved handover from Lua to Zig that preserves compatible durable state, counters, nonces, and outbox identity, prevents dual writers, and has a tested rollback or explicit rejoin/reprovision path.

**Blocked by:** z7-deployment-qualification

## Acceptance criteria

- [ ] The cutover runbook defines backup, validation, drain, stop, handover, start, readiness verification, traffic switching, monitoring, and abort ownership.
- [ ] A rehearsal transfers representative tenant, gateway, device, session, counter, nonce, idempotency, audit, and outbox state without identity loss or incompatible interpretation.
- [ ] Lua is stopped or isolated before Zig accepts writes; an automated or operational guard prevents simultaneous writers for the same live session.
- [ ] In-flight and uncertain downlink attempts are reconciled without reusing counters, nonces, event IDs, or logical delivery effects.
- [ ] Rollback is demonstrated using the compatible preserved state, or the runbook explicitly proves when rejoin/reprovision is required and prevents unsafe state reuse.
- [ ] Post-cutover Lua comparison, Zig parity, readiness, connector, queue, and radio checks produce auditable results with unresolved deviations listed and owner-assigned.
- [ ] The final decision records whether the rewrite is accepted for production, deferred, or rejected under the ADR reconsideration criteria.

## Out of scope

Operating both systems as simultaneous writers, silently changing incompatible schemas, or declaring production readiness without the recorded rehearsal evidence.
