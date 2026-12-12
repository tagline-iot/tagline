# Implementation slice: z1-runtime-storage-contracts

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Objective](#objective)
- [Requirement IDs](#requirement-ids)
- [Scope and source of truth](#scope-and-source-of-truth)
- [Scope](#scope)
- [Acceptance gates](#acceptance-gates)
- [State](#state)
- [Handoffs](#handoffs)
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Proposed slices](#proposed-slices)
- [Remaining limitations](#remaining-limitations)

</details>
<!-- docs-nav:end -->

## Objective

Establish the Pigeon-ready Zig application shell and durable storage contracts: bounded actor lifecycle, typed versioned SQLite KV persistence, indexed repositories, migrations, same-connection outbox support, restart recovery, and explicit resource limits without accepting Pigeon traffic.

## Requirement IDs

ADR-0004 §Z1,ADR-0004 KV practices 1-9,ADR-0004 invariants 3/4,ADR-0002,ADR-0003,LUA-ACTOR,LUA-OUTBOX,FIX-DURABLE,FIX-TENANTS

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0004 §Z1; ADR-0004 invariants 3/4; LUA-ACTOR; FIX-TENANTS | `pigeon-lns-zig-rewrite/ADR-001-zig.md` §Decision, §Invariants 3–4, and §Z1; `pigeon-lns-lua/SPEC.md` §§3.0–3.5, 6, 11, 13; Z0 parity ledger/actor fixtures (not present in this checkout) | `src/lib/actor/actor.zig`; `src/app.zig`; `src/app/server.zig`; `src/app/config.zig`; `src/lib/zeromq.zig`; `src/test_root.zig` | Actor lifecycle plus bounded admission/overflow, copied-envelope, tenant identity, handler failure/recovery, stop/join, and allocation-failure tests | Focused host tests show bounded admission and deterministic overload, no borrowed data crosses the async boundary, shutdown joins every worker, and committed state reloads after actor failure; no Pigeon listener starts |
| ADR-0004 KV practices 1–9; ADR-0004 invariants 3/4; ADR-0002; FIX-DURABLE; FIX-TENANTS | `pigeon-lns-zig-rewrite/ADR-001-zig.md` §SQLite key/value persistence practices 1–9 and Stored value/version format; `docs/adr/0002-sqlite-kvstore.md`; Z0 typed-record/tenant/durable fixtures (not present in this checkout) | `src/lib/db.zig`; `src/lib/db/sqlite/storage.zig`; `src/app/migrations.zig`; `src/app/repository/impl/kv_repository.zig`; `src/app/repository/impl/tenants_repository.zig`; `src/app/repository/repository.zig`; `src/app/repository/transaction.zig` | Envelope/codec; fresh/upgrade/reopen/rollback; namespaced key and tenant mismatch; malformed/unknown/mismatched/unsupported versions; CAS conflict; duplicate/missing key; stale-index repair; busy/full storage; bounded reads and allocation cleanup | Typed repository round trip persists `kind`, `kv_format`, `schema_version`, `revision`, tenant identity, payload, and timestamp; incompatible data fails closed, explicit indexes/uniqueness stay atomic, and revisions survive reopen |
| ADR-0004 §Z1; ADR-0004 invariants 3/4; ADR-0003; LUA-OUTBOX; FIX-DURABLE; FIX-TENANTS | `pigeon-lns-zig-rewrite/ADR-001-zig.md` §Decision, §SQLite practices 4–9, §Invariants 3–4; `docs/adr/0003-transactional-outbox.md`; `pigeon-lns-lua/SPEC.md` §§9.1–9.3, 12.2–12.4; Z0 durable/outbox fixtures (not present in this checkout) | `src/app/repository/impl/outbox_repository.zig`; `src/app/repository/transaction.zig`; `src/app/outbox/relay.zig`; `src/app/outbox/transport.zig`; `src/app/outbox/*_test.zig`; `src/app/migrations.zig` | Atomic commit/rollback and commit-fault; stable binary event identity; claim/lease fencing; acknowledgement; retry/dead-letter; retention/replay; backpressure; expired-lease recovery; transport outside write transactions | One `Transaction` connection commits or rolls back business state and outbox payload together; relay recovery and stale-token tests prove at-least-once identity and bounded batches without network I/O in write transactions |

## Scope

### Included

- Application composition needed to host the runtime and storage contracts without enabling Semtech, LoRaWAN, MQTT, or management ingress.
- Bounded actor envelope/lifecycle/admission semantics, explicit ownership and cleanup, configuration/resource limits, and restart-oriented recovery hooks.
- Typed, namespaced, tenant-aware, versioned KV records with codecs, revisions/CAS, migrations, indexes, and transaction-safe repository APIs.
- Same-connection transactional outbox primitives and bounded claim/lease/ack/retry/recovery contracts represented by the existing relay foundation.
- Focused Zig tests and documentation updates needed to make these contracts observable.

### Excluded

- Pigeon protocol or Semtech traffic, LoRaWAN codecs/crypto, join processing, radio scheduling, tenant/device/session domain repositories, management endpoints, deployment packaging, and cutover.
- Root-key handling or an OS-isolated join service.
- Exactly-once delivery, external-service atomicity, replication, encryption-at-rest, and production readiness claims.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | not applicable: no `ui/` paths changed |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='actor|kv|migration|transaction|outbox|relay'` (or the narrowed command for the selected split), then `make tagline-host-ci` before completion | pass: focused suite and full host CI exited 0 |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

## State

- Status: `superseded`
- Owner review: `closed`
- Last workflow result: `cancelled after repeated umbrella-scope findings`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Actor: spawn/socket/thread/allocation failure cleanup; invalid or oversized envelopes; full mailbox/admission queue; expired work; handler failure; stop with queued messages; repeated stop/deinit; restart with only committed state; no leaked registry entries or live workers.
- KV: fresh database; migration upgrade and idempotent rerun; rollback on DDL/codec/commit failure; reopen; missing/duplicate key; CAS conflict; unsupported envelope/format/schema; malformed JSON and identity mismatch; stale/missing index; busy/locked and disk/full errors; bounded decoded payload and transaction sizes.
- Outbox: duplicate event ID; binary/empty payload; business mutation plus event commit/rollback; claim and queue limits; lease expiry/new fencing token; stale ack/retry; retry/dead-letter/retention/replay; transport failure after claim/ack; restart before/after publish and relay shutdown; no network I/O during a write transaction.
- Resource measurements must record configured capacities and overflow policy for actor mailboxes/admission, decoded records, transactions, and outbox batches. The shell must not bind Pigeon traffic.

## Proposed slices

- z1-runtime-actor-shell: Establish the Pigeon-ready bounded actor/application shell, lifecycle cleanup, configuration limits, and restart hooks without accepting Pigeon traffic [ADR-0004 §Z1, ADR-0004 invariants 3/4, LUA-ACTOR, FIX-TENANTS]
- z1-typed-kv-contracts: Establish typed versioned tenant-aware KV envelopes, codecs, revisions/CAS, migrations, and explicit indexed repository primitives [ADR-0004 KV practices 1-9, ADR-0004 invariants 3/4, ADR-0002, FIX-DURABLE, FIX-TENANTS]
- z1-transactional-outbox: Establish same-connection state-plus-outbox transactions and bounded durable relay claim, lease, retry, dead-letter, retention, and recovery behavior [ADR-0004 §Z1, ADR-0004 invariants 3/4, ADR-0003, LUA-OUTBOX, FIX-DURABLE, FIX-TENANTS]

## Remaining limitations

- This umbrella was superseded because it combines three independently reviewable subsystems. The actor-shell and typed-KV portions are complete sibling slices; the remaining work is tracked in [z1-transactional-outbox](../../../plans/slices/z1-transactional-outbox.md).
- The detailed §Z1/KV/invariant text is in `pigeon-lns-zig-rewrite/ADR-001-zig.md`, referenced by the concise adoption record `docs/adr/0004-pigeon-lns-zig-rewrite.md`.
- `LUA-ACTOR`, `LUA-OUTBOX`, `FIX-DURABLE`, and `FIX-TENANTS` are labels, not files. The frozen parity ledger and neutral fixture IDs are maintained by the completed Z0 slice; the ledger still records explicit execution gaps for tenant-domain and outbox parity.
- The typed KV schema and repository are now provided by `kvstore_records`/`kvstore_indexes` and the application codec boundary. Existing transaction/outbox tests remain foundation evidence; the missing work for this umbrella is the separately proposed transactional-outbox qualification.
- `pigeon-lns-lua/SPEC.md` distinguishes release-0.1 behavior from target actor machinery; any adopted target behavior must be recorded as a deviation rather than silently claimed as Lua parity.
- Pass 1 re-check (planning): the first two proposed slices already exist as `z1-runtime-actor-shell` and `z1-typed-kv-contracts` (both `ready_for_owner_review`, commits 36170e8 and f62d0b1). Only `z1-transactional-outbox` remains unbuilt; this umbrella slice should be closed or replaced by that one rather than coded as a whole.
