# Establish bounded same-connection transactional outbox behavior for the Pigeon-ready application shell, including durable event identity, claim and lease fencing, retry/dead-letter transitions, retention and restart recovery without network I/O in write transactions.

<!-- docs-nav:start -->
[Docs](../../README.md) · [All contents](../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**Slice:** `z1-transactional-outbox`  
**Requirements:** ADR-0004 §Z1,ADR-0003,LUA-OUTBOX,FIX-DURABLE,FIX-TENANTS  
**Blocked by:** none (can start at once)  
**Queue:** [SLICES.md](../SLICES.md)  

## What to build

Establish bounded same-connection transactional outbox behavior for the Pigeon-ready application shell, including durable event identity, claim and lease fencing, retry/dead-letter transitions, retention and restart recovery without network I/O in write transactions.

State the behavior a user or caller sees when this is done, across every layer
the slice touches. Describe behavior, interfaces, and contracts rather than files
or line numbers, which move.

## Acceptance criteria

- [ ] Focused host tests prove business state and outbox payload commit or roll back atomically on one SQLite connection, and relay tests prove bounded claims, lease expiry fencing, retries, dead-lettering, retention, and restart recovery; make tagline-host-ci and dokku check pass.

## Out of scope

What this slice leaves to another one.
