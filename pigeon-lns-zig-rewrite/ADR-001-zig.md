# ADR-001: Rewrite pigeon-lns in Zig

- **Status:** Proposed; records the current owner direction, pending review against the Zig project on the other development machine
- **Date:** 2026-11-11
- **Decision owners:** Pigeon maintainers

## Context

The current production reference is the LuaJIT/Luvit and C system in
[`pigeon-lns-lua`](../pigeon-lns-lua/README.md). It handles Semtech UDP gateway traffic,
deduplication and routing, tenant-scoped device sessions, OTAA join,
authenticated uplinks, durable downlinks, management HTTP, and connector
delivery. The authoritative behavior is the implementation, migrations,
protocol requirements, and executable tests; the previous rewrite notes are
planning documents, not proof of parity.

The prior rewrite preparation selected Elixir/OTP. This ADR supersedes that
language direction for new rewrite work. The target is Zig. The owner reports
that the separate Zig project already has initial actor-model, durable outbox,
and SQLite-backed key/value storage foundations. The copy in this workspace
(`examples/pigeon-lns-zig`) is only a partial scaffold and does not establish
the state of that other project or verify those foundations. Reconcile the two
trees and record their exact revision before implementation slices begin.

The rewrite is justified only if the Zig system preserves the existing
security, durability, timing, tenant isolation, and API contracts while
remaining operable on its intended host/target. Zig provides explicit data
layouts, integer widths, error handling, and allocation control, but does not
provide OTP-style process supervision or crash isolation automatically. The
actor runtime, bounded admission, restart/recovery, and resource limits are
therefore application responsibilities. SQLite remains the durable source of
truth. The application will use its SQLite-backed key/value store as the
canonical persistence interface for domain records, including devices, users,
tenants, sessions, gateways, configuration, and queued work. This keeps the
physical schema flexible as domain records evolve while retaining SQLite
transactions and durable recovery. Actor memory is only a cache of committed
records.

## Decision

Rewrite the Pigeon LNS application in Zig in dependency-ordered, independently
reviewable slices. Keep Lua running as the behavior reference until the new
system has passed parity and operational gates. Keep the protocol and wire
contracts language-neutral. Reuse the existing Zig actor, outbox, and SQLite
key/value foundations where inspection confirms they meet the required
contracts; extend them behind stable interfaces rather than porting Lua class
and module structure mechanically. Persist business records through a typed,
versioned key/value repository over SQLite. Do not make application code issue
ad hoc SQL against the key/value implementation or treat arbitrary unvalidated
blobs as domain objects. Use SQLite tables/indexes for the KV envelope and the
secondary indexes or constraints needed for safe lookup, uniqueness, and
transactional work queues; record payloads remain the canonical domain
representation.

The initial runtime profile is a single active writer for each session and one
SQLite database authority. Every actor/message boundary carries version, type,
correlation ID, and tenant identity as applicable. Work admission and mailboxes
must be bounded, actor ownership fenced, and actors reconstructed from committed
state after failure. Outgoing application events are inserted in the same
transaction as the accepted state transition and delivered through a durable,
idempotent outbox. Preserve the isolated join-service boundary for root keys;
an in-process Zig actor alone is not an OS security boundary.

Do not run Lua and Zig as simultaneous writers for the same live sessions.
Shadow comparison, when useful, uses isolated state and cannot send real
downlinks or mutate production nonces/counters.

## SQLite key/value persistence practices

The flexible schema is a storage implementation choice, not permission to make
domain data untyped or opaque. Apply these practices to every repository that
stores business records:

1. **Use typed repository APIs.** Define a Zig record type and codec for each
   aggregate (for example `Tenant`, `Device`, `User`, `Session`, and
   `Gateway`). Validate on decode and before write: required fields, lengths,
   enums, integer ranges, tenant ownership, and cross-field invariants. Return
   explicit `NotFound`, `InvalidRecord`, `UnsupportedVersion`, and storage
   errors; do not silently default malformed or unknown values.
2. **Use stable, namespaced keys.** Define canonical key constructors such as
   `tenant/<tenant-id>/device/<device-id>` and
   `tenant/<tenant-id>/session/<activation-id>`. Escape or encode components
   unambiguously, normalize identifiers once at the boundary, and include
   tenant ID wherever the record is tenant scoped. Never form keys by
   concatenating untrusted values without an encoding rule.
3. **Version the stored representation.** Every value follows the envelope
   and version rules below. Decode only supported versions. Upgrade with
   explicit, repeatable migrations or versioned read-transform-write steps;
   keep backups and test upgrades from prior fixtures. Do not infer schema
   from whichever fields happen to be present.
4. **Keep indexes and uniqueness explicit.** A KV scan is not a query plan.
   Maintain SQLite indexes or small lookup tables for access paths such as
   DevEUI/JoinEUI, DevAddr plus tenant, user name, and due outbox work. Enforce
   uniqueness and referential constraints in SQLite where practical. Update
   records and indexes atomically; test stale-index repair and duplicate keys.
5. **Make domain transitions atomic.** Repository operations should express
   named transitions, not expose a sequence of independent `get`/`put`s.
   Read/validate, compare expected revision, write the new record and lookup
   indexes, update idempotency state, and enqueue required outbox events in a
   single SQLite transaction. For example, accepting an uplink must atomically
   persist the new frame counter and its application event. Use optimistic
   revision checks or the single-writer/actor ownership rule to prevent lost
   updates.
6. **Make retries and deletion deliberate.** Give externally retried commands
   stable idempotency keys and persist their outcomes with the state change.
   Define tombstone/retention behavior for deletion, audit records, and
   references; do not let a key disappearing implicitly erase required
   security or audit history. Outbox delivery remains at-least-once with
   consumer-visible event IDs and deduplication.
7. **Treat key/value payloads as sensitive data.** Never log payloads,
   credentials, session keys, or raw key names when they can reveal tenant or
   device identifiers. Root keys stay in the isolated join service. Define
   encryption-at-rest and key provisioning separately; SQLite does not provide
   them automatically.
8. **Bound reads, writes, and maintenance.** Avoid full-store scans in packet
   paths; paginate administrative listings and cap decoded record sizes,
   transaction duration, retries, and mailbox/admission queues. Surface
   corruption, disk-full, busy/locked, and unsupported-version failures rather
   than continuing with partial in-memory state. Add a consistency checker for
   key/envelope/index mismatches and a tested backup/restore procedure.
9. **Test the storage contract.** Test codecs independently, then repository
   behavior against SQLite: fresh and upgraded stores, duplicate and missing
   keys, revision conflicts, transaction rollback, crash points, malformed
   payloads, unknown versions, tenant isolation, busy/full database, and
   outbox atomicity. An in-memory KV fake cannot establish transaction or
   durability claims.

Keep frequently queried or protocol-critical fields duplicated in indexed
metadata only when necessary, with one documented source of truth and atomic
updates. If a value participates in security decisions, decode, validate, and
check it transactionally; hiding it in a flexible payload does not weaken that
requirement.

### Stored value and version format

Keep three version counters separate because they answer different questions:

- **`kv_format`** versions the common envelope/codec itself. It changes only
  when the representation or envelope interpretation changes.
- **`schema_version`** versions the payload schema for one record `kind`. It
  changes when that kind's persisted shape or interpretation changes. Versions
  are positive, monotonically increasing integers scoped to `kind`; never
  reuse a number or assume every kind advances together.
- **`revision`** is an optimistic concurrency counter for one key. New records
  start at 1. Every successful mutation increments it by exactly 1, regardless
  of whether the payload schema changed. It is not a schema version and is
  not reset after migration.

The SQLite KV adapter stores the following columns (names are normative for
the application-facing contract; physical names can differ if the adapter
preserves the same guarantees):

```text
kv_entries(
  key             TEXT PRIMARY KEY,
  kind            TEXT NOT NULL,
  kv_format       INTEGER NOT NULL,
  schema_version  INTEGER NOT NULL,
  revision        INTEGER NOT NULL CHECK (revision >= 1),
  tenant_id       TEXT NULL,
  payload         BLOB NOT NULL,
  updated_at_ms   INTEGER NOT NULL
)
```

`payload` is UTF-8 JSON in the initial format, encoded by the Zig standard JSON
codec. Binary protocol material uses a documented base64 encoding, not an
implicit string or host-endian integer. JSON object field names are stable
wire names; adding, removing, renaming, changing the type of, or changing the
meaning of a persisted field requires a `schema_version` change and a migration
decision. Do not serialize Zig struct memory layout. The envelope's `key`,
`kind`, and `tenant_id` must agree with the decoded payload identity. A
`tenant_id` is null only for explicitly global records such as tenant
directory entries and global configuration.

Use a narrow SQLite `user_version` or `schema_migrations` ledger for changes to
the physical KV tables, indexes, and constraints. That database migration
number is independent of both envelope and payload versions. Maintain a
version registry in source/docs by record kind, for example:

| Kind | Current schema version | Change note |
| --- | ---: | --- |
| `tenant` | 1 | Initial tenant record |
| `device` | 1 | Initial provisioned device record |
| `session` | 1 | Initial activation/session record |

For a new kind, start at schema version 1. For a payload change, add a named
step `kind vN -> vN+1`, retain fixtures for each released version, and update
the registry and codec together. Version-specific decoders produce the current
typed domain value; version-specific encoders write only the current version.
All stored data must be decoded and validated before it can influence routing,
authorization, counters, nonce allocation, or other security decisions.

Reads follow a fail-closed compatibility policy:

1. Missing `kv_format` is accepted only by an explicit legacy-import path that
   identifies and validates the known old representation; ordinary reads do
   not guess a version.
2. A supported older `schema_version` is decoded through every migration step
   in order. In the initial single-writer profile, upgrade and rewrite the
   record to the current schema inside the same transaction as the operation
   that first needs it (lazy migration). Large stores may use a bounded,
   resumable background migration, but normal reads must still understand old
   versions until the sweep completes.
3. A newer unknown `kv_format` or `schema_version`, invalid JSON, mismatched
   identity, or failed migration returns a typed incompatibility/corruption
   error. Do not overwrite, default, partially decode, or silently quarantine
   it as an ordinary not-found result. Mark affected service readiness
   unhealthy when a required record cannot safely be read.
4. Migration failure rolls back the full transaction. Migrations are
   deterministic, bounded, testable against checked-in prior-version fixtures,
   and preserve security-sensitive values exactly. Never reset frame counters,
   join nonces, idempotency keys, or outbox delivery identity during a schema
   upgrade.

Writes use compare-and-swap semantics: update/delete requires the caller's
expected `revision`; SQL applies the mutation only when `key` and `revision`
match, and increments revision atomically. A missing record uses insert-only
semantics. A revision conflict returns `Conflict` for the application to
reload, re-evaluate, and retry within a bounded policy. Multi-record domain
transitions still use one SQLite transaction; per-key revision checks do not
replace transaction atomicity. On the single-writer actor path, revision
checks remain useful protection against stale messages, cache writes, and
future concurrency changes.

Schema compatibility is distinct from historical audit/version history. The
KV row holds the current value only. If a domain requires a record of prior
business states, define a separate append-only revision/event record and
retention policy rather than overloading `schema_version` or `revision`.

## Invariants

1. Verify MIC and validate tenant/session ownership before changing durable
   state. Commit counters, nonce/session changes, idempotency records, and
   resulting outbox entries atomically where the transition requires them.
2. A rejected or unauthenticated packet never advances counters or nonces.
3. Tenant identity scopes every relevant query, actor key, message, and event;
   equal DevAddr values in different tenants remain isolated.
4. Durable state is authoritative. A crash/restart reloads committed state;
   retries cannot create duplicate logical effects.
5. Gateway ACK and RX scheduling paths are bounded and independent of slow
   connectors. Downlink timing uses concentrator `tmst`, including wraparound,
   not wall-clock time.
6. Root keys remain inside the isolated join boundary and never enter logs,
   generic events, crash output, or the main application state.
7. API, ZeroMQ coexistence messages, Semtech UDP behavior, and persisted data
   remain compatible until an explicit migration/contract change is accepted.

## Proposed rewrite slices

Each slice records the Lua source revision, relevant requirement IDs, fixture
IDs, commands/results, and known deviations in a Zig parity ledger. A slice is
complete only when its gate passes; compiling the service or having Lua tests
pass is not Zig parity evidence.

| Slice | Scope and principal Lua seams | Acceptance gate |
| --- | --- | --- |
| **Z0 — Baseline and neutral fixtures** | Freeze Lua revision; inventory current tests, migrations, endpoints, and protocol scope. Export language-neutral vectors for bytes, counters, errors, clocks, tenant cases, and durable effects. Inspect the remote Zig foundations and record Zig/compiler/dependency revisions. | Fixtures run against Lua; every behavior row has a source and owner; disagreements with normative LoRaWAN requirements are listed for adjudication. Zig actor/outbox/KV semantics, transaction capabilities, limits, and target build are documented. |
| **Z1 — Zig runtime and storage contracts** | Adapt the Zig application shell, config, logging, bounded actor lifecycle, SQLite-backed KV adapter, versioned record envelope/codecs, indexes, migrations, and outbox to Pigeon contracts. Keep typed repositories behind application-facing interfaces. | Host build and tests; KV and record contract tests; migration on fresh and existing DB; transaction rollback and restart recovery demonstrated; bounded mailboxes/admission and shutdown behavior measured. No Pigeon traffic is accepted yet. |
| **Z2 — Pure protocol and crypto parity** | Port binary/EUI/frame codecs, MIC and payload crypto interfaces, counters, join parsing, EU868/RX1 policy, and existing MAC/ADR behavior by small subareas. Lua native C ABI and protocol requirements provide reference seams. | Independent known-answer vectors, malformed/boundary cases, exact endian and typed-error expectations pass. Crypto implementation/interface review confirms constant-time MIC comparison and no secret diagnostics. |
| **Z3 — Tenant identity and durable repositories** | Port tenant/gateway/device/session/user resolution, candidate selection, provisioning records, idempotency, and named atomic transitions from `apps/repository/` and `lib/tenancy/` onto typed SQLite KV repositories. | Two-tenant isolation fixtures pass, including colliding DevAddr; record codecs and schema upgrades pass; indexed lookups and uniqueness remain consistent; fresh/upgrade migrations, rollback, busy/full storage, duplicate command, and injected transaction-failure cases preserve security state. |
| **Z4 — Actor ownership and OTAA join** | Integrate gateway/router dispatch with bounded tenant/device owners, lifecycle, fencing, reload, and isolated join service. Port `apps/join/` and actor recovery semantics. | Join Request to committed session/Join-Accept is correct and idempotent under crash/retry; nonce replay rejects; stale owners cannot commit; root keys are confined to the join OS boundary. |
| **Z5 — Complete radio path** | Semtech UDP ingress/codec, gateway state and deduplication; authenticated uplink; application outbox; durable downlink queue, RX1 scheduling, TX_ACK and outcome persistence. | End-to-end `OTAA → authenticated uplink → durable event → RX1 → TX_ACK` passes simulated and gateway integration cases. Duplicate, bad MIC, replay, missing route, deadline, loss/reordering, restart, and `tmst` wrap have explicit outcomes. |
| **Z6 — Management and connectors** | Port the OpenAPI surface, auth/scopes, tenant administration, pagination/revisions/audit/redaction, webhook configuration and delivery retries. | Endpoint contract and authorization matrix match the accepted Lua behavior; connector stalls/failures/retries preserve durable delivery identity; deviations are approved and documented. |
| **Z7 — Deployment qualification** | Package the Zig service, SQLite storage, and isolated join component for each supported target; add health/readiness, upgrade, backup, and recovery procedures. | Target build and physical boot where hardware is available; storage/network failure behavior, restart and power-loss recovery, resource bounds, latency, queue rejection, and RX1 deadline budget are measured. Host tests alone do not close this slice. |
| **Z8 — Cutover and rollback rehearsal** | Define data/schema compatibility, stop/drain procedure, operator runbook, and one-writer handover from Lua. | Rehearsed backup and cutover preserve counters/nonces/outbox and resolve uncertain downlink attempts without reuse. Rollback uses current compatible state or explicit rejoin/reprovision recovery; dual writers are prevented. |

Slices may be split further when a protocol, persistence, or operational
boundary is independently reviewable. Dependencies should not be reordered to
build a broad but unverified end-to-end shell.

## Consequences

### Positive

- The target language and the existing Zig foundation are aligned, reducing
  the amount of new runtime infrastructure needed if the reported primitives
  satisfy the contracts.
- Explicit representation and allocation choices can make packet parsing,
  integer boundaries, and resource budgets easier to review.
- A neutral fixture corpus gives the rewrite and future implementations a
  durable behavioral reference independent of Lua module structure.

### Costs and risks

- Zig requires explicit design and evidence for supervision, restart policy,
  mailbox bounds, actor fencing, overload behavior, and memory ownership.
- The other-machine Zig project has not been inspected here; claims about its
  actor, outbox, and KV guarantees are inputs to verify, not accepted facts.
- Crypto, LoRaWAN edge cases, HTTP/API behavior, deployment, and data migration
  remain substantial porting work. The language decision does not reduce the
  parity gates.
- SQLite may serialize writes; transaction duration and radio deadlines need
  target workload measurements. Flexible payload schemas move more validation,
  indexing, and migration discipline into application repositories. Key/value
  semantics alone do not establish multi-record atomicity or tenant safety.
- The previous Elixir planning files will be stale until rewritten or clearly
  marked superseded. Do not use their Elixir-specific phases as Zig completion
  evidence.

## Reconsideration

Reconsider this decision if inspection shows the Zig foundations cannot provide
bounded ownership, atomic state-plus-outbox commits, recoverable actor identity,
or reliable target packaging without disproportionate custom machinery; if
representative radio load cannot meet agreed memory/latency/deadline budgets; or
if the isolated join security boundary cannot be maintained. A localized native
or runtime component can be evaluated for a demonstrated gap before changing
the whole-server direction.

## References

- Current Lua behavior and architecture: [`docs/ARCHITECTURE.md`](../pigeon-lns-lua/docs/ARCHITECTURE.md),
  [`docs/FLOWS.md`](../pigeon-lns-lua/docs/FLOWS.md), [`docs/DATABASE.md`](../pigeon-lns-lua/docs/DATABASE.md),
  [`docs/SPEC.md`](../pigeon-lns-lua/docs/SPEC.md), and the tests under `pigeon-lns-lua/tests/`.
- Existing rewrite decision background: [`pigeon-lns-rewrite-decision.md`](../pigeon-lns-lua/docs/pigeon-lns-rewrite-decision.md).
- Partial Zig workspace scaffold in the parent workspace: `examples/pigeon-lns-zig`.
- Industry patterns informing these rules: [MongoDB schema versioning](https://www.mongodb.com/docs/manual/data-modeling/design-patterns/data-versioning/schema-versioning/), [Azure Cosmos DB schema versioning](https://learn.microsoft.com/en-us/samples/azure-samples/cosmos-db-design-patterns/schema-versioning/), and [DynamoDB optimistic locking with a version attribute](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/BestPractices_OptimisticLocking.html).
