# ADR-0017: LNS Zig rewrite from the OCaml implementation

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Accepted  
**Date:** 2026-12-17  
**Supersedes:** [ADR-0004](0004-pigeon-lns-zig-rewrite.md)

## Context

[ADR-0004](0004-pigeon-lns-zig-rewrite.md) named the Lua Pigeon LNS as the
behavioral reference for the Zig rewrite. The implementation being rewritten
is the OCaml/Eio LNS in the sibling `tagline-lns` repository: its libraries
(`lorawan_codec`, `lorawan_crypto`, `eio_actor`, `thrift_*`, `wiretype`,
`observability`, `storage`, `lns_*`) and its tests are what the Zig code is
ported from. Two references would leave every parity question with two answers.

The rest of ADR-0004 still holds: SQLite as the durable store, state and
outbox events committed together, bounded actors, root keys behind an isolated
join service, fail-closed codecs, and qualification before cutover.

## Decision

We will rewrite the LNS from the OCaml implementation, not from Lua.

- The OCaml code and its tests are the specification. Tests are ported one to
  one, tier by tier, and differential checks compare the Zig binaries with the
  OCaml build (golden bytes, RPC exchanges, CLI oracles).
- The OCaml repository is read-only from this project: never edited, used as
  the spec and the differential oracle.
- The rulebook is [the LNS port rulebook](../lns-port/PORTING.md); its
  decisions D1–D8 and the file map `MODULES.tsv` govern layout, libraries and
  order. The tiers in `MODULES.tsv` replace the Z0–Z8 queue as the order of
  work; code already written under that queue is merge material (PORTING §3).
- Persistence goes through the shared `dbstore` package, as kvstore does. The
  LNS keeps its own database files and schema so that databases written by the
  OCaml build and the Zig build open in either (rollback).
- Kept from ADR-0004: the storage, outbox, actor, join-isolation, codec and
  qualification rules, and one writer per live session during cutover (OCaml
  and Zig are never simultaneous writers; shadow runs use isolated state).

Out of scope: the Lua Pigeon implementation as a parity source.

## Consequences

Parity evidence comes from one place: the OCaml tests and the OCaml binaries.
The Pigeon planning package and the Z-slice handoffs stay as history; where
they cite Lua behavior, the OCaml behavior wins. Revisit if the OCaml
implementation is retired before cutover, or if a behavior exists only in Lua.

Update, 2026-12-31: the port of `eio_actor` was removed. Its only user, the
transmit schedule, runs on one loop thread and never waits, so it is a plain
struct (PORTING D1). The LNS has no actors.
