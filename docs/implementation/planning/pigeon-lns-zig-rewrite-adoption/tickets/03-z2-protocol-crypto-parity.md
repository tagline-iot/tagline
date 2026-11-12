# Port pure protocol and cryptographic behavior

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** A standalone Zig protocol and crypto layer that can encode and decode Pigeon radio values, validate EUIs and frames, reconstruct counters, parse joins, apply EU868/RX1 policy, and preserve existing MAC/ADR behavior with typed failures.

**Blocked by:** z1-runtime-storage-contracts

## Acceptance criteria

- [ ] Known-answer fixtures for binary codecs, EUI encoding, endian rules, MIC calculation and verification, payload encryption, join parsing, counters, EU868 policy, RX1 timing, MAC commands, and ADR pass in Zig.
- [ ] Malformed, truncated, boundary, replay, invalid-counter, invalid-EUI, unsupported-region, and invalid-timing cases return the specified typed errors without partial state changes.
- [ ] MIC comparison is constant-time, secrets are absent from diagnostics and generic events, and crypto interfaces do not expose root keys outside the approved join boundary.
- [ ] Lua and Zig fixture outputs match for every covered protocol subarea, with any intentional deviation recorded and approved.
- [ ] The protocol package has no SQLite, actor, transport, HTTP, or business-policy dependency.

## Out of scope

Persisting sessions, tenant lookup, actor ownership, Semtech UDP ingress, join-service process isolation, downlink delivery, and application event emission.
