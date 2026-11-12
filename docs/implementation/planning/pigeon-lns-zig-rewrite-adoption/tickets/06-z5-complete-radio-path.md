# Complete the durable radio path

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** An end-to-end radio flow from Semtech UDP ingress through gateway state, deduplication, authenticated uplink, durable application events, RX1 downlink scheduling, TX_ACK handling, and persisted outcomes.

**Blocked by:** z4-actor-otaa-join

## Acceptance criteria

- [ ] A simulated gateway demonstrates OTAA, authenticated uplink acceptance, durable application event creation, RX1 downlink scheduling, gateway transmission, and TX_ACK outcome persistence.
- [ ] Semtech packet parsing, gateway identity, reception ordering, deduplication, and tenant routing match the neutral fixture corpus.
- [ ] Bad MIC, replayed or invalid counters, missing route, duplicate packet, malformed packet, deadline expiry, loss, reordering, restart, and `tmst` wraparound each produce an explicit expected outcome.
- [ ] Accepted uplink state changes, counters, idempotency records, and outbox events commit atomically; rejected packets advance neither counters nor nonces.
- [ ] Gateway ACK and RX scheduling remain bounded and independent of slow connector delivery; queue rejection and overload are visible without silent loss.
- [ ] Restart during ingress, scheduling, outbox relay, or TX_ACK processing preserves durable identity and does not reuse counters, nonces, or logical downlinks.
- [ ] The complete path passes Lua comparison fixtures and gateway integration tests; host-only compilation is not accepted as the gate.

## Out of scope

Management API parity, webhook configuration, deployment qualification, physical hardware testing, cutover, and rollback rehearsal.
