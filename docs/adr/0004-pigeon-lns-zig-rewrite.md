# ADR-0004: Pigeon LNS Zig Rewrite

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Superseded by [ADR-0017](0017-lns-zig-rewrite-from-the-ocaml-implementation.md)  
**Date:** 2026-11-12
**Source:** `pigeon-lns-zig-rewrite/ADR-001-zig.md`

## Context

Pigeon LNS has an existing Lua implementation that remains the behavioral
reference for Semtech UDP traffic, tenant and device state, OTAA, authenticated
uplinks, durable downlinks, management APIs, and connector delivery. The Zig
rewrite must preserve those contracts and provide executable parity evidence;
the language change alone is not evidence of compatibility.

The project already contains reusable Zig foundations for bounded actors,
SQLite-backed typed KV persistence, and a transactional outbox. Existing
storage and outbox work is implementation material for the rewrite and must be
validated against Pigeon requirements rather than duplicated as a parallel
system.

## Decision

Adopt the Pigeon LNS rewrite in Zig, replacing the prior Elixir direction for
new rewrite work while retaining compatible decisions from [ADR-0002](0002-sqlite-kvstore.md)
and [ADR-0003](0003-transactional-outbox.md).

The rewrite will:

- keep Lua as the reference until parity and operational gates pass;
- use typed, versioned, tenant-scoped SQLite KV repositories as the durable
  source of truth;
- commit accepted state transitions and required outbox events together;
- enforce bounded actor admission, ownership fencing, recovery, and shutdown;
- keep root keys inside an isolated join-service boundary;
- require explicit codecs, schema versions, revisions, indexes, idempotency,
  validation, and fail-closed compatibility errors; and
- qualify deployment, backup, recovery, resource, latency, and cutover behavior
  before production use.

The approved implementation queue is [Pigeon LNS Zig rewrite adoption](../implementation/planning/pigeon-lns-zig-rewrite-adoption/SLICES.md),
with mandatory order Z0 through Z8:

1. baseline and neutral parity fixtures;
2. Zig runtime and durable storage contracts;
3. protocol and cryptographic parity;
4. tenant-scoped durable repositories;
5. actor ownership and isolated OTAA join;
6. the complete durable radio path;
7. management and connector contracts;
8. deployment qualification; and
9. one-writer cutover and rollback rehearsal.

## Consequences

This provides a clear, reviewable migration path and reuses the current Zig
storage/outbox foundations. It also makes parity, protocol edge cases,
supervision, security boundaries, resource limits, and operational recovery
explicit implementation responsibilities. Lua and Zig must not be simultaneous
writers for the same live sessions; shadow comparison uses isolated state.

The decision is reconsidered if the Zig foundations cannot meet bounded
ownership, atomic state-plus-outbox commits, actor recovery, target packaging,
radio timing, or join-service isolation requirements.
