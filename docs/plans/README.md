# Plans

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md)
<!-- docs-nav:end -->

Work in flight: the roadmap, the current status, and bounded slices of work.
These change often; mark each with a status word and a date so a reader can
tell what is current.

## What belongs here

- A status page: what is planned, in progress, done, blocked, or deferred.
- A plan or slice for work that spans sessions: goal, scope, gates, and what is left.

## What does not

- Decisions and their reasons (write an [ADR](../adr/README.md)).
- Durable gotchas (write a [memory note](../memory/README.md)).

## Documents

<!-- docs-list:start -->
- [Pigeon LNS Z2 protocol slices](SLICES-z2-protocol-crypto.md)
- [Slices](SLICES.md)
- [MQTT native TLS contract](mqtt-native-tls-contract.md)
- [Establish bounded same-connection transactional outbox behavior for the Pigeon-ready application shell, including durable event identity, claim and lease fencing, retry/dead-letter transitions, retention and restart recovery without network I/O in write transactions.](slices/z1-transactional-outbox.md)
- [Implement pure Zig binary, EUI, frame, join, and provider-independent cryptographic behavior with Lua parity fixtures and constant-time verification.](slices/z2-codec-crypto.md)
- [Implement pure Zig frame-counter reconstruction and rejection semantics with fixture-backed before/after-state verification.](slices/z2-counters.md)
- [Implement pure Zig EU868/RX1 timing and radio policy, MAC commands, and ADR behavior with Lua parity fixtures.](slices/z2-eu868-mac-adr.md)
<!-- docs-list:end -->
