# Pigeon LNS Z2 protocol slices

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

These slices implement the approved split of the Pigeon LNS Zig rewrite's Z2
protocol and cryptography work. Run them in order with `slicer queue`.

- z2-codec-crypto: Implement pure Zig binary, EUI, frame, join, and provider-independent cryptographic behavior with Lua parity fixtures and constant-time verification. [ADR-0004 §Z2,ADR-0004 invariants 1,2,6,7,LUA-CODEC,LUA-CRYPTO,FIX-BYTES,FIX-CRYPTO]
- z2-counters: Implement pure Zig frame-counter reconstruction and rejection semantics with fixture-backed before/after-state verification. [ADR-0004 §Z2,ADR-0004 invariants 1,2,7,LUA-COUNTERS,FIX-COUNTERS] (after: z2-codec-crypto)
- z2-eu868-mac-adr: Implement pure Zig EU868/RX1 timing and radio policy, MAC commands, and ADR behavior with Lua parity fixtures. [ADR-0004 §Z2,ADR-0004 invariants 1,2,7,LUA-EU868,FIX-BYTES] (after: z2-counters)
