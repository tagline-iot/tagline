# Implementation slice: quickjs-standalone-subproject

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

Make QuickJS a root-level standalone Zig subproject, move reusable QuickJS FFI and the kvstore QuickJS adapter out of kvstore, and make kvstore core builds independent of QuickJS.

## Requirement IDs

ADR-002 §7,standalone QuickJS subproject

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §7 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: QuickJS is a capability-scoped adapter with Promise-based collections and no arbitrary SQL or SQLite handles. The supplied `§7` label is not a literal ADR heading; the Decision text and the `kvstore-quickjs`/extraction history are the operative behavior source. | Preserve the existing adapter behavior while moving `kvstore/src/quickjs.zig`, `kvstore/src/quickjs_test.zig`, `kvstore/examples/storage.js`, and the reusable FFI/shim into the root-level `quickjs/` subproject. The adapter must import the published/core `kvstore` and `kvstore_async` modules, not reach into SQLite implementation details. Update `kvstore/README.md` and `quickjs/README.md` for the new ownership and shutdown contract. | The moved adapter tests continue to cover capability-bound put/get/delete/scan, JSON and `Uint8Array` values/keys, collection isolation, quotas, Promise settlement, failed posts, cancellation, GC/finalization, queued and in-flight work, repeated close/deinit, and the storage example transcript. | `cd quickjs && zig build test` passes twice with isolated global caches, including standalone FFI and adapter behavior; the example target passes; source inspection shows no SQL/SQLite C API in the QuickJS package and no QuickJS import in the kvstore core. |
| standalone QuickJS subproject | The slice objective and current `kvstore/quickjs/README.md`, `kvstore/build.zig`, and `kvstore/build.zig.zon` establish the intended reusable module but currently place it inside the kvstore package. The exact package name is not prescribed; the objective requires a root-level standalone Zig subproject with reproducible dependency wiring. | Add root-level `quickjs/build.zig`, `quickjs/build.zig.zon`, `quickjs/src/`, C shim, README, and example assets. Pin QuickJS-ng and consume the local `../kvstore` package as a dependency. Remove QuickJS dependency resolution, C sources, adapter module, and QuickJS test steps from `kvstore/build.zig`/`build.zig.zon`; keep `kvstore` and `kvstore_async` buildable/testable by themselves. | Standalone FFI tests exercise the single translated QuickJS API, sentinels, byte copying, runtime/context ownership, pending jobs, rooted values, and idempotent teardown. Core tests remain the existing root, lifecycle, async, recovery, and benchmark targets. | `cd quickjs && zig build test` succeeds without importing a second QuickJS translation; `cd kvstore && zig build test` succeeds with no QuickJS dependency available/resolved; `rg` boundary checks confirm QuickJS is reachable only from the standalone package and adapter package. |

## Scope

### Included

- Move the reusable QuickJS module, C shim, adapter, QuickJS tests, and checked-in storage example from `kvstore/` into a root-level `quickjs/` Zig subproject.
- Give the new subproject its own build manifest and dependency graph: pinned QuickJS-ng, local `kvstore` package dependency, standalone FFI test target, adapter test target, and example target.
- Rewire imports and package manifests so the adapter uses `kvstore`/`kvstore_async` as public module dependencies and the kvstore core package has no QuickJS option, dependency, source path, or link step.
- Preserve the existing adapter API and behavior, including capability scoping, quotas, encoding, Promise/error mapping, completion ownership, runtime-thread delivery, and shutdown order.
- Update package READMEs to document where each layer lives, how to run core versus QuickJS checks, and the local-package dependency/shutdown boundary.
- Add or move only the tests needed to prove the new package boundary; retain core/recovery/benchmark coverage unchanged.

### Excluded

- Changes to SQLite schema, synchronous CRUD/scan/TTL/atomic semantics, `AsyncStore` queue behavior, capability policy, quotas, Promise-visible API, or protocol/application code beyond import/build wiring.
- A new QuickJS binding, new JavaScript features, authorization redesign, arbitrary SQL or SQLite handle exposure, libuv integration, or performance/recovery claims.
- Integrating the root application build with QuickJS; this slice establishes the standalone subproject and its package tests only.
- Releasing or publishing either package, replacing the local `../kvstore` dependency with a registry version, or changing unrelated root `tagline` build targets.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | Run `cd quickjs && zig build test` twice with separate global caches; run `cd quickjs && zig build quickjs-example-test`; run `cd kvstore && zig build test` twice with separate global caches; run `zig fmt --check` over both subprojects, `git diff --check`, `zig version`, and source/build boundary inspection. | pass: independently observed QuickJS 13/13 tests twice, example 3/3, kvstore core 42/42 twice, Zig 0.16.0, clean formatting/diff checks, one `@cImport` and one shim, and no QuickJS imports in kvstore source/build. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: independently observed `errors=0`, `issues=[]`, `warnings=0`, `ok=true`, exit 0 |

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

- A missing QuickJS dependency, malformed local package link, or incompatible C/FFI declaration must fail the `quickjs` package clearly while `cd kvstore && zig build test` remains independently runnable without resolving QuickJS.
- The standalone C shim and translated API must remain singular and shared by the FFI and adapter modules; sentinel values, byte copying, string conversion, runtime/context creation, pending jobs, and rooted values must preserve the existing behavior.
- Adapter initialization failures must release partially initialized runtime-adjacent state, prefixes, queues, and resolver roots exactly once. QuickJS tests must retain the existing failure coverage for conversion and allocation paths.
- A storage operation must settle exactly one Promise on success, storage error, queue full/closed admission, quota/conversion failure, failed host post, cancellation, or runtime close. Accepted host completions must be delivered or cancelled before context destruction; dropped posts must be drained on the owner thread.
- GC/finalization before and after completion, collection values outliving the public runtime binding, queued work, worker-in-flight work, repeated close/deinit, and late completions must not dereference freed state or release a result twice.
- The local `../kvstore` package link must be resolved from the standalone package's manifest/build graph and must not make the core package depend back on `quickjs`; core tests must include source/build inspection for this acyclic direction.
- If a standalone target is restarted after a failed build, its cache and temporary database paths must remain isolated; the coding/testing roles should use separate global caches for repeated runs.

## Remaining limitations

- ADR-002 does not prescribe the exact root-level directory/package name, public module names, or whether the adapter and reusable FFI use separate source files. Coding must choose the smallest stable layout, document it in `quickjs/README.md`, and keep one C API translation.
- The current tree already has an intermediate extraction under `kvstore/quickjs`; the implementation must move or recreate it at root level without accidentally retaining duplicate source/build ownership in `kvstore`.
- The exact Zig 0.17 compiler build from the ADR is not available as a requirement guarantee; later roles must report `zig version` actually observed. The current repository history used Zig 0.16.0.
- The UI test gate does not apply because no `ui/` path is in scope.
- The standalone package's local `../kvstore` dependency is intentionally a pre-merge repository link; publishing/releasing a stable package and replacing that link are outside this slice.

## Slice sizing

This is one reviewable boundary move. The root package layout, adapter relocation, manifest rewiring, and independent core/QuickJS tests must land together: splitting them would leave either QuickJS still coupled to kvstore's build or the moved adapter without a verified dependency. Existing storage and JavaScript semantics remain unchanged.
