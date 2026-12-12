# Implementation slice: quickjs-module-extraction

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

Extract reusable QuickJS runtime/FFI infrastructure from kvstore into a standalone module, move kvstore storage bindings into a separate adapter, and prove kvstore core builds without QuickJS.

## Requirement IDs

ADR-002 §7,QuickJS module extraction

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §7 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: `zig-kvstore` exposes a capability-scoped QuickJS adapter with Promise-based collections and never gives JavaScript arbitrary SQL or SQLite handles. The ADR has no literal §7 heading; this Decision text and the S07 queue entry are the operative source. | Extract the reusable QuickJS runtime/FFI, C shim, QuickJS value conversion, and lifecycle primitives from `kvstore/src/quickjs.zig` into a standalone QuickJS module; keep tenant/collection capability policy and `AsyncStore` calls in a separate kvstore storage adapter. Update the relevant package manifests/build modules and `kvstore/README.md`; add a standalone-module README if the new package has a public package surface. | Move/reshape the existing QuickJS tests so standalone FFI/runtime tests exercise the extracted module and storage adapter tests exercise Promise collections, capability scoping, JSON/`Uint8Array` conversion, failed posts, GC, and shutdown. Preserve `kvstore/src/root_test.zig`, `async_test.zig`, recovery, and benchmark targets. | The standalone QuickJS module builds and its FFI/runtime tests pass; the adapter integration tests pass with the same Promise and lifecycle contract; `kvstore` core tests/build complete with no QuickJS dependency or QuickJS source in the core module. |
| QuickJS module extraction | Objective and the existing `kvstore/src/quickjs.zig`, `kvstore/src/cshim/quickjs_shim.c`, `kvstore/build.zig`, and `kvstore/build.zig.zon`: current code combines reusable engine/FFI concerns with kvstore policy and storage calls. The extraction must preserve public behavior while making the dependency direction explicit. | New standalone module/package owns QuickJS headers/library, one translated C API, sentinel/value-copy helpers, and runtime/context-safe reusable lifecycle abstractions. The kvstore adapter owns `Capability`, tenant/collection prefixing, quota policy, storage method registration, result encoding/decoding, and the `kvstore_async` completion bridge. The synchronous `kvstore` root and asynchronous core remain usable without importing the adapter. | Add/retain compile-level tests for the standalone public API and adapter tests for cross-boundary use; assert there is one shared QuickJS C API module (no incompatible duplicate `@cImport`), no SQLite symbols in standalone code, and no QuickJS imports in `kvstore` core build/test paths. | Separate standalone and adapter test commands both pass twice; a clean-cache core build/test succeeds while the QuickJS dependency is unavailable or excluded; source/build inspection confirms dependency direction and no QuickJS reachability from `kvstore/src/root.zig` or `kvstore/src/async.zig`. |

## Scope

### Included

- Split the current QuickJS implementation at the reusable/runtime-versus-storage
  boundary. The standalone module owns QuickJS dependency acquisition, headers,
  C shim/FFI declarations, value/byte helpers, and runtime/context ownership
  primitives. The kvstore adapter owns collection methods, capability identity,
  scoped keys, storage encoding, quota checks, and AsyncStore completion policy.
- Rewire build manifests and module imports so the core `kvstore` and
  `kvstore_async` modules, their tests, recovery executable, and benchmark do
  not require QuickJS. Provide an explicit adapter/QuickJS build target that
  depends on the standalone module and the kvstore async API.
- Move or split the existing real-runtime tests without reducing coverage:
  Promise settlement, JSON and binary values, collection isolation, failed
  host posts, accepted-completion cancellation, GC/finalizers, owner/runtime
  teardown, queued and worker-in-flight work, and repeated cleanup.
- Document the new module boundary, dependency setup, public adapter contract,
  and required shutdown order in the package README(s). Keep the ADR as the
  source of the capability-scoped behavior; add an ADR only if implementation
  chooses a new enduring policy rather than this mechanical extraction.

### Excluded

- Changes to the synchronous SQLite schema/API, AsyncStore queue semantics,
  Promise-visible collection behavior, capability rules, quota policy, or
  protocol/application code except the imports and build wiring required by
  the extraction.
- A second QuickJS binding, a general JavaScript runtime framework, arbitrary
  SQL/SQLite exposure, libuv integration, protocol adapters, or moving
  QuickJS-specific policy into `src/lib`/the synchronous core.
- New authorization semantics, retries, recovery/benchmark behavior, or
  performance claims beyond proving the existing targets still build and pass.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | not applicable: no `ui/` path is in scope |
| Focused behavior | always | Run the standalone QuickJS module tests and the kvstore adapter tests twice with isolated global caches; run the kvstore core `test` target with QuickJS excluded/unavailable; run `zig version`, formatting, `git diff --check`, and source/build boundary inspection. The exact target names must be recorded by coding/testing after the extraction. | pass: standalone FFI/runtime tests 2/2 twice, adapter tests 11/11 twice, and core-only tests 42/42 twice; boundary inspection shows one QuickJS translation and no QuickJS imports in core |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `errors=0`, `issues=[]`, `warnings=0` |

## State

- Status: `ready_for_owner_review`
- Owner review: `pass`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- A missing or incompatible QuickJS dependency/FFI declaration fails the
  standalone module or adapter target clearly, but does not prevent the core
  `kvstore`/`kvstore_async` build from compiling and testing.
- The standalone C shim and translated API must preserve QuickJS sentinel
  values, byte copying, string conversion, Promise/runtime calls, and context
  ownership. Allocation or initialization failure must release partial FFI,
  runtime, resolver, and adapter state exactly once.
- A storage adapter operation must still settle one Promise on success,
  storage error, queue-full/closed admission, failed host post, conversion
  failure, cancellation, or runtime close. A completion accepted by the host
  must be delivered or cancelled before QuickJS context destruction; a dropped
  post must be drained on the runtime owner thread.
- GC/finalization before and after completion, collection objects outliving
  the public runtime handle, queued work, worker-in-flight work, repeated
  close/deinit, and late completions must not dereference freed runtime state
  or release a result twice.
- Core-only tests must exercise SQLite/async behavior with no QuickJS headers,
  library, C shim, or adapter import. The adapter must continue to use the
  existing copied-request and completion ownership contracts rather than
  reaching into SQLite directly.

## Remaining limitations

- ADR-002 §7 is narrative rather than a literal heading, so the Decision text
  and S07 queue entry remain the authoritative behavior source. The ADR does
  not prescribe the standalone module's exact directory, package name, or
  helper API; coding must choose one stable, minimal boundary and document it.
- The current implementation puts both infrastructure and storage behavior in
  `kvstore/src/quickjs.zig` and its tests. The plan names ownership by concern,
  not a mandatory filename; coding must keep the adapter's public API and
  existing behavior while making the new module import direction explicit.
- Build-system support for a local standalone module dependency (if it becomes
  a separate package) must be reproducible in this repository. Do not rely on a
  system-only QuickJS installation or duplicate C translation units.
- The compiler target remains ADR-002's selected Zig build; later roles must
  report the actual `zig version` and not claim Zig 0.17 compatibility without
  observing it. No UI gate applies.

## Slice sizing

This is one reviewable extraction. The runtime/FFI API, storage adapter, build
dependency graph, and tests form one boundary change: splitting them would
leave either the core still QuickJS-coupled or the adapter untestable. The
existing QuickJS behavior is preserved; schema, async semantics, and protocol
work remain outside the slice.
