RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-10.

## Changed paths

- `docs/implementation/slices/quickjs-module-extraction/slice.md`
- `docs/implementation/slices/quickjs-module-extraction/PLANNING_HANDOFF.md`

No code, tests, package manifests, or unrelated documentation were changed.

## Requirement mapping

- `ADR-002 §7`: The ADR has no literal numbered §7 heading. I mapped the
  supplied reference to the Decision text requiring a capability-scoped,
  Promise-based QuickJS adapter, with no arbitrary SQL or SQLite handles, and
  to the S07 entry in `docs/implementation/SLICES.md`. The current owner is
  the mixed implementation in `kvstore/src/quickjs.zig`, backed by
  `kvstore/src/async.zig` and the QuickJS build/shim in `kvstore/build.zig`
  and `kvstore/src/cshim/quickjs_shim.c`. The coding change must preserve the
  adapter's existing JS behavior while moving reusable FFI/runtime/value
  lifecycle infrastructure into a standalone QuickJS module. Adapter tests
  remain responsible for capability-scoped collection operations, Promise
  settlement, bytes/JSON conversion, and shutdown. Acceptance is two passing
  standalone/adapter runs plus a core-only build/test with no QuickJS
  dependency.
- `QuickJS module extraction`: This is derived from the slice objective and
  current code rather than a separate ADR. `kvstore/src/quickjs.zig` currently
  owns all of: the `@cImport("quickjs.h")` API, sentinel and byte-conversion
  shim declarations, runtime/context state, Promise rooting, class/finalizer
  handling, capability/tenant/collection policy, quota checks, scoped keys,
  storage encoding, and AsyncStore completion callbacks. The new standalone
  module must own only reusable QuickJS engine/FFI and lifecycle concerns; the
  kvstore adapter must own storage policy and `kvstore_async` integration. The
  build graph must make `kvstore`/`kvstore_async` core modules independent of
  QuickJS. Acceptance is source/build inspection showing one shared QuickJS C
  API translation, no QuickJS imports from `kvstore/src/root.zig` or
  `kvstore/src/async.zig`, and successful independent core and adapter tests.

## Commands and results

- `sed -n '1,260p' /Users/viktornareiko/Code/side/tagline/.agents/skills/dokku/SKILL.md`:
  passed; the dokku workflow requires reading documentation indexes/searching
  before planning and running the docs check before completion.
- `sed -n '1,360p' AGENTS.md`: passed; repository layering, lifecycle,
  verification, and slice-role constraints were read.
- `sed -n '1,220p' docs/README.md` and `sed -n '1,220p'
  docs/memory/README.md`: passed; the documentation index and empty memory
  index were read as required.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-002'`:
  passed; it located `docs/adr/0002-sqlite-kvstore.md` and the implementation
  queue. Searches combining all QuickJS terms returned no single section, so
  the ADR, queue, and relevant predecessor records were read directly.
- `sed -n '1,240p' docs/adr/0002-sqlite-kvstore.md`, `sed -n '1,260p'
  docs/implementation/SLICES.md`, and `sed` of `kvstore/README.md`:
  passed; the ADR Decision/Consequences, S07 ordering, current core/async/
  QuickJS contract, and required lifecycle behavior were inspected.
- `rg --files kvstore` and `find kvstore -name AGENTS.md -o -name CLAUDE.md`:
  passed; the package contains `build.zig`, `build.zig.zon`, `src/root.zig`,
  `src/async.zig`, `src/quickjs.zig`, `src/quickjs_test.zig`, and the C shim;
  no nested guidance file applies.
- `sed`/`rg` inspection of `kvstore/src/quickjs.zig`, `quickjs_test.zig`,
  `async.zig`, `root.zig`, `build.zig`, `build.zig.zon`, and
  `quickjs_shim.c`: passed; the mixed ownership boundary and existing tests
  for conversion, capabilities, quotas, GC/finalization, failed posts,
  cancellation, and queued/in-flight shutdown were verified from source.
- `git status --short --branch` and `git log -8 --oneline --decorate`:
  passed; branch is `feat/quickjs-module-extraction`, based at the completed
  QuickJS example/completion-queue work, and the slice directory was the only
  pre-existing untracked path.
- `zig version`: returned `0.16.0`.
- `git diff --check`: exited 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  returned `{"errors":0,"issues":[],"ok":true,"warnings":0` (exit 0).

The core/adapter implementation and its future focused tests do not exist as
separate targets yet, so no post-change build or behavior test is claimed in
this planning session.

## Findings

- `kvstore/src/quickjs.zig` is currently a single large module combining
  reusable QuickJS FFI/runtime mechanics with kvstore-specific capability,
  quota, encoding, collection methods, and AsyncStore completion policy. The
  extraction should preserve the existing public adapter behavior rather than
  redesign it.
- `kvstore/build.zig` currently resolves the QuickJS dependency, compiles the
  QuickJS engine and C shim, and wires both adapter and example tests. The
  core `kvstore` and `kvstore_async` module definitions themselves do not
  need QuickJS, so the build can be separated without changing SQLite or
  AsyncStore semantics.
- The existing `c_api` export exists specifically to prevent host tests from
  creating a second incompatible `translate-c` module. The extracted module
  must retain one shared public C API and move the shim with it.
- `AsyncStore.Completion.deliver` releases queue accounting before invoking
  the callback, and accepted completions remain host-owned until delivery or
  cancellation. The adapter/runtime split must retain this ordering so a
  final callback can destroy adapter state safely.
- The existing README describes QuickJS as part of the kvstore package and
  includes the storage adapter contract. The coding role must revise that
  documentation to identify the standalone QuickJS module and the separate
  adapter/core dependency graph; no new ADR is needed for a mechanical
  extraction unless an enduring alternative boundary is chosen.
- The slice is correctly sized as one change. Runtime/FFI extraction,
  adapter relocation, build rewiring, and test relocation are one boundary;
  splitting them would leave the core coupled or the adapter unverified.
- No message from the slice owner was received during this session.

## Limitations

- The exact standalone directory/package name and helper API are not
  prescribed by ADR-002. The plan requires a reproducible standalone module
  and explicit dependency direction, but coding must choose the smallest
  stable layout and record it in README documentation.
- This session did not implement or verify the extraction, QuickJS package
  resolution, adapter behavior, core-without-QuickJS build, or moved tests.
  Those are coding/testing/review responsibilities.
- The available compiler is Zig 0.16.0 while ADR-002 targets Zig 0.17; later
  roles must report the compiler they actually run and avoid unverified
  compatibility claims.
- No system QuickJS installation was assumed. The standalone module must pin
  or otherwise reproduce its QuickJS headers/library; a system-only dependency
  is not sufficient for the isolated package gate.
- The UI test gate does not apply because no `ui/` path is in scope.

## Next handoff

The coding role should first choose and document the standalone module layout,
then move the QuickJS C shim/FFI and runtime/value lifecycle code without
duplicating `@cImport` translation units. Keep capability, tenant/collection
prefixing, quota, storage encoding, collection methods, and AsyncStore
completion adaptation in the kvstore adapter. Rewire manifests so core tests,
recovery, and benchmark do not load QuickJS; provide separate adapter/QuickJS
test targets and preserve the existing example. Update README documentation
for module ownership and shutdown order. The testing role should independently
run standalone, adapter, and core-only targets twice and probe failed posts,
GC/finalization, cancellation, queued/in-flight shutdown, and no-QuickJS core
compilation. Architecture review should verify no QuickJS symbols leak into
the synchronous/async core, no SQLite symbols enter the standalone module,
there is one C API translation, and completion/runtime ownership remains
exactly-once.
