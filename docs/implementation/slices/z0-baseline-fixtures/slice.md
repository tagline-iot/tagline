# Implementation slice: z0-baseline-fixtures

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
- [Remaining limitations](#remaining-limitations)

</details>
<!-- docs-nav:end -->

## Objective

Freeze the authoritative Lua and Zig revisions, inventory Pigeon behavior, and export a deterministic language-neutral parity fixture corpus with a completed parity ledger before any Pigeon traffic implementation.

## Requirement IDs

ADR-0004 §Z0,ADR-0004 invariants 3/4/7,LUA-BASELINE,FIX-BYTES,FIX-COUNTERS,FIX-TENANTS,FIX-DURABLE

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| `ADR-0004 §Z0` | [ADR-0004](../../../adr/0004-pigeon-lns-zig-rewrite.md) and the source ADR's Z0 row | `pigeon-lns-zig-rewrite/ADR-001-zig.md`; `docs/implementation/planning/pigeon-lns-zig-rewrite-adoption/tickets/01-z0-baseline-fixtures.md`; this slice's `DISCOVERY.md`, `PARITY_LEDGER.md`, and neutral fixture directory | Ledger-completeness check plus deterministic fixture-runner test | Frozen revisions, inventory, neutral corpus, runner results, Zig-foundation assessment, owners, and deviations are all present and linked before Z1 is allowed to start |
| `ADR-0004 invariants 3/4/7` | [ADR-0004](../../../adr/0004-pigeon-lns-zig-rewrite.md), invariants 3, 4, and 7; detailed normative behavior in `pigeon-lns-zig-rewrite/ADR-001-zig.md` | Tenant-scoped Lua actor/repository seams; durable transition/outbox/recovery seams; API, ZeroMQ, Semtech, and persisted-message seams listed in the ledger | Fixture cases for colliding tenant identities, committed-vs-rolled-back/restarted state, stable message/persisted representations, and explicit compatibility errors | Each invariant has at least one passing fixture and one negative or failure/restart case, with the Lua source seam and requirement row recorded |
| `LUA-BASELINE` | `pigeon-lns-lua/AGENTS.md`, `pigeon-lns-lua/docs/README.md`, `pigeon-lns-lua/docs/rewrite/PARITY.md`, executable Lua code/migrations/tests | `pigeon-lns-lua/lib`, `apps`, `migrations`, `tests`, `docs/api/openapi.yaml`, and native ABI; freeze `git -C pigeon-lns-lua rev-parse HEAD` and record tool/dependency/target profile | Existing Lua unit/integration suites are the oracle; add only the Z0 fixture exporter/runner coverage needed to execute the selected rows | The ledger records the exact Lua revision, source seam, test evidence, owner, protocol scope, migration/API inventory, and every uncovered behavior as a named fixture gap |
| `FIX-BYTES` | Lua `lib/lorawan/binary.lua`, `eui_validator.lua`, `frame.lua`, gateway `semtech_codec.lua`, and native ABI/tests; `pigeon-lns-lua/docs/rewrite/PARITY.md` fixture contract | Neutral corpus under the slice's fixture directory, using lowercase hex, explicit widths, and distinct empty/absent/null values | Known-answer encode/decode and malformed/truncated/boundary cases from `lorawan_binary_test.lua`, `eui_value_test.lua`, `lorawan_frame_codec_test.lua`, `semtech_codec_test.lua`, and native tests | Lua runner emits byte-for-byte deterministic JSON results for all byte/EUI vectors; repeated runs have identical canonical output |
| `FIX-COUNTERS` | Lua `lib/lorawan/frame_counter.lua`, `apps/repository/uplink_repository.lua`, session/downlink transitions, and counter tests | Counter vectors include first use, advance, rollover, replay, gap, exhaustion, invalid width, and downlink allocation with fixed clocks/state | `lorawan_frame_counter_test.lua`, `frame_counter_policy_test.lua`, `frame_counter_accept_test.lua`, `session_counter_test.lua`, `transition_repo_test.lua`, and relevant protocol-path tests | Successful and rejected counter cases produce the documented result/error category and state delta; rejected inputs never advance security state |
| `FIX-TENANTS` | Lua `lib/tenancy/{tenant_id,session_selection,resolution,gateway_access}.lua`, tenant/gateway/session repositories, migrations, and tenant-resolution tests | Tenant vectors include equal DevAddr across tenants, gateway ownership, disabled/missing/ambiguous candidates, normalized IDs, and cross-tenant lookup/update attempts | `tenant_id_test.lua`, `tenant_resolution_test.lua`, `tenant_resolution_repo_test.lua`, `gateway_database_authority_test.lua`, `management_tenant_test.lua`, and provisioning/integration tests | Every tenant-sensitive operation carries tenant identity and colliding identifiers remain isolated; failures are explicit and deterministic |
| `FIX-DURABLE` | Lua storage/transition repositories, outbox worker, actor durable identity/recovery, migrations, and `pigeon-lns-lua/docs/rewrite/PARITY.md` | Durable vectors capture transaction commit/rollback, restart reload, idempotent redelivery, actor message identity, outbox payload/effect, lease/retry/dead-letter, and fixed timestamps | `sqlite_test.lua`, `transition_repo_test.lua`, `durable_actor_recovery_test.lua`, `actor_recovery_test.lua`, `outbox_worker_test.lua`, and process acceptance evidence | The runner compares before/after durable state and effects, preserves event/message identity on retry, and distinguishes committed state from rolled-back or lost work |

## Scope

### Included

- Freeze the Lua reference revision and record the local Zig workspace revision, compiler/dependency/target evidence that is actually available, and ownership of each ledger row.
- Inventory Lua modules, migrations, endpoints, actor/message contracts, protocol profile, and executable tests at the frozen revision; link each behavior row to a requirement and fixture or a named gap.
- Define and check one language-neutral, canonical fixture schema and export deterministic vectors for bytes/EUIs, counters, errors, clocks, tenant isolation, actor messages, durable transitions, outbox effects, and representative API responses.
- Add a Lua-side fixture runner/export command and a reproducibility check; keep the runner observational and do not alter Pigeon traffic behavior.
- Assess the available Zig actor, KV, SQLite transaction, outbox, recovery, bounds, and target-build foundations, recording unsupported remote capabilities as deviations or blockers rather than inferring them.
- Produce `DISCOVERY.md` and `PARITY_LEDGER.md` in this slice directory as the reviewable Z0 evidence package.

### Excluded

- Any Semtech UDP, LoRaWAN, HTTP, actor, repository, storage, or connector implementation in Zig; Z0 only exports the contract and evidence needed by later slices.
- Changing Lua behavior, migrations, normative LoRaWAN requirements, API contracts, or existing test expectations.
- Cryptographic secret fixtures, production tenant/device data, production counters/nonces, live downlinks, simultaneous Lua/Zig writers, and hardware/target qualification.
- Resolving disagreements between Lua behavior and normative requirements; record each disagreement with an owner and follow-up requirement instead.
- Claiming the separate/remote Zig project is assessed when it is not reachable from this checkout.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | From the Lua reference root, run the new fixture exporter/runner with fixed environment and compare canonical output twice; run the focused Lua tests for every ledger family. Also run `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`. | passed in independent testing correction pass 7; canonical output matched byte-for-byte at 2876 bytes, including the default corpus path, all focused Lua suites passed, and docs check passed |

## State

- Status: `ready_for_owner_review`
- Owner review: `pending`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Malformed, truncated, empty, absent, null, wrong-width, out-of-range, and unsupported-version fixture inputs must return stable error categories without partial output.
- Counter replay, excessive gap, rollover/exhaustion, invalid EUI/tenant, disabled resource, ambiguous match, and cross-tenant collision cases must not mutate state.
- Durable cases must cover commit, injected failure/rollback, process or actor restart, redelivery, duplicate logical command, outbox lease expiry, retry, dead-letter, and stable event/message identity.
- Fixed clocks and canonical ordering must make repeated runner executions byte-identical; generated IDs, wall time, random lease tokens, secrets, and host paths must be excluded or normalized only where the contract permits.
- Fixture and runner limits must be bounded; oversized payloads/messages, too many candidates, unavailable Lua tooling, missing native library, unavailable remote Zig checkout, and unsupported target/compiler must fail with an explicit diagnostic and ledger status.
- The runner must clean temporary databases and processes on success and failure and must not write to production `var/data` or mutate the checked-in Lua baseline.

## Remaining limitations

- The frozen Lua revision is observable in this checkout (`16393b43b014ee6d48e0d7284a2ab56bae0c3893`, dated 2026-09-07); the coding role must capture the final revision again immediately before export and treat any drift as a baseline change.
- The current workspace revision is `646488e4cc8b0bcb499c920b114c6ed6bcf07355`; it is local foundation evidence, not proof of the separate remote Zig project's revision or target capabilities.
- The coding environment reports Zig `0.16.0` with host target `aarch64-macos.26.7.2`; this is local toolchain evidence, not qualification of the separate remote Zig project.
- Existing Lua parity documentation calls its matrix a starting inventory; Z0 must not mark unexamined rows verified. The owner for each row and every normative disagreement must be explicitly assigned in `PARITY_LEDGER.md`.
- The slice is appropriately bounded as a discovery/export gate: it adds evidence and a deterministic runner, not protocol or storage behavior. If the remote Zig project requires network/another-machine access or if the fixture runner needs a substantial protocol implementation, stop and propose a follow-up slice rather than expanding Z0.
