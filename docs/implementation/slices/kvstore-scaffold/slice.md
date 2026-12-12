# Implementation slice: kvstore-scaffold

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
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Create a standalone Zig kvstore package with build files, SQLite dependency, and public exports; prove the core compiles without QuickJS or libuv.

## Requirement IDs

ADR-002 §14,S01

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §14, S01 | [ADR-002](../../../adr/0002-sqlite-kvstore.md) Decision: implement `zig-kvstore` as a synchronous SQLite core independent of libuv, QuickJS, LoRaWAN, and MQTT; Open validation: verify the selected Zig compiler and SQLite FFI during S01. The queue entry in [SLICES.md](../../SLICES.md) defines this slice's scaffold objective. The ADR has no literal §14 heading, so “§14” is retained as the supplied requirement label and the decision/S01 text is the operative specification. | New standalone package under `kvstore/`: package `build.zig`/`build.zig.zon`, source root and public API export module, and vendored SQLite dependency wiring. Keep the existing application `build.zig` and `src/` integration out of scope. | Add a package compile/smoke test that imports the public root and references its exported API, with no QuickJS or libuv imports. The test should exercise only scaffold-level exports; CRUD/lifecycle behavior belongs to S02–S05. | From `kvstore/`, the package's isolated Zig build/test command completes using SQLite and does not require the repository's root build, QuickJS, or libuv. A source/dependency inspection confirms the package dependency graph contains SQLite only for this slice. |

## Scope

### Included

- A self-contained `kvstore/` Zig package with its own build manifest and
  package manifest, targeting the compiler version supported by the repository
  and recording the SQLite source dependency.
- The package's public root module and stable scaffold exports, sufficient for
  a consumer/smoke test to import the package without reaching into private
  implementation paths.
- Minimal SQLite FFI/dependency wiring needed to compile the core package and
  its smoke test. Keep the FFI surface narrow; do not expose raw SQLite handles
  as part of the public API unless the package contract requires it.
- A focused compile/test check proving the standalone package does not pull in
  QuickJS, libuv, the application, or protocol adapters.
- Any package-local README or reference note needed to explain the standalone
  build command and public entry point; do not alter ADR-002's decision text.

### Excluded

- SQLite open/close lifecycle, pragmas, migrations, error mapping, CRUD,
  scans, TTL, transactions, CAS, counters, or other runtime behavior assigned
  to S02–S05.
- The asynchronous worker/libuv adapter, QuickJS adapter, tenant capability
  enforcement, LoRaWAN/MQTT integration, and protocol semantics.
- Changes to the root application build, existing `src/lib/db` implementation,
  application repositories, or the root test suite. The existing application
  database code is reference context, not the new package's implementation.
- UI changes, release/publishing work, cross-compilation claims, or benchmark
  and crash-recovery validation.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `cd kvstore && zig build test`; inspect the package dependency/source graph with `rg -n 'quickjs|libuv|uv_c|QuickJS|libuv' kvstore` and confirm no matches; run `zig version` and record the compiler used. |  |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` |  |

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

- A clean checkout or empty package cache must be able to resolve the declared
  SQLite dependency and compile the package; a failed fetch or unsupported Zig
  version must fail clearly rather than silently using the root application
  build.
- Missing, malformed, or incompatible SQLite headers/FFI declarations must
  produce a deterministic compile failure. The coding role should keep any
  generated dependency/cache output in ignored directories and rerun the
  isolated command after cleanup.
- Repeated `zig build test` runs must not leave open SQLite resources, temporary
  database files, or non-ignored generated files. Since this slice has no
  runtime store yet, the smoke test should not invent lifecycle coverage; it
  only needs to avoid allocating resources.
- Verify that the package remains compilable when the repository's QuickJS and
  libuv-related sources are unavailable. Do not make the focused gate depend on
  the root `build.zig` or system libuv installation.
- Public exports must remain usable from the package root while implementation
  modules stay replaceable in later slices; a missing export is a compile-time
  failure of the smoke test.

## Remaining limitations

- The supplied requirement names “ADR-002 §14”, but ADR-002 currently has no
  numbered §14 section. This plan maps it to the ADR Decision, the S01 entry in
  `docs/implementation/SLICES.md`, and the ADR's S01 open-validation bullet;
  the owner should correct the citation in a later documentation-only change if
  exact section numbering is required.
- The exact package directory layout, SQLite dependency revision, and public
  symbol names are not prescribed by ADR-002. The coding role should choose a
  conventional Zig package root, keep the exported surface minimal, and record
  the chosen names in the handoff. Do not infer future CRUD APIs in this
  scaffold.
- The host currently reports Zig 0.16.0 while ADR-002 names Zig 0.17 as its
  target. S01 must validate the actual compiler used and record whether the
  package manifest/build syntax is compatible; this slice must not claim Zig
  0.17 validation without running that compiler.
- No new user-facing documentation page is required by this scaffold unless
  the package's build/public-entry-point behavior cannot be understood from its
  manifest and a short package README. The slice plan and ADR remain the
  authoritative implementation records.

## Slice sizing

This is one reviewable slice. Package manifests, SQLite dependency wiring,
public-root exports, and an isolated compile smoke test are tightly coupled:
the package cannot prove its independence until all four exist. Runtime SQLite
behavior and adapters are explicitly sequenced into later slices, so splitting
this scaffold would create no useful independently testable behavior.
