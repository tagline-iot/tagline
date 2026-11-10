RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-10.

## Changed paths

- `docs/implementation/slices/quickjs-standalone-subproject/slice.md`
- `docs/implementation/slices/quickjs-standalone-subproject/PLANNING_HANDOFF.md`

No code, tests, package manifests, or unrelated documentation were changed.

## Requirement mapping

- `ADR-002 §7`: The ADR has no literal §7 heading. I mapped the supplied reference to the Decision text requiring a capability-scoped, Promise-based QuickJS adapter with no arbitrary SQL or SQLite handles. The current behavior owner is `kvstore/src/quickjs.zig`, with tests in `kvstore/src/quickjs.zig` and `kvstore/src/quickjs_test.zig`, and FFI/runtime ownership in `kvstore/quickjs/src/root.zig` plus its C shim. The implementation must move these concerns into the root-level `quickjs/` package without changing the public collection behavior or lifecycle contract. Acceptance is two standalone package test runs, the example target, and boundary inspection showing no QuickJS path in kvstore core.
- `standalone QuickJS subproject`: The current commit is an intermediate extraction: `kvstore/quickjs` is reusable in source shape, but `kvstore/build.zig` still resolves QuickJS and builds the adapter, FFI, and examples, while `kvstore/build.zig.zon` still declares QuickJS. The plan moves the FFI and adapter/test/example assets to a root-level package with its own manifest, pins QuickJS-ng there, and links the local `../kvstore` package. `kvstore/build.zig`/`.zon` then own only SQLite core and async targets. Acceptance is independent `quickjs` and `kvstore` builds with one QuickJS C translation and no core-to-QuickJS import edge.

## Commands and results

- `sed -n '1,300p' AGENTS.md`: passed; repository layering, lifecycle, verification, and role constraints were read.
- `sed -n '1,220p' docs/README.md` and `sed -n '1,220p' docs/memory/README.md`: passed; documentation routing and the empty memory index were read.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-002 QuickJS standalone kvstore quickjs'`: passed; the combined query had no single matching section, so ADR-002, the implementation queue, and predecessor slice records were inspected directly.
- `sed -n '1,280p' docs/adr/0002-sqlite-kvstore.md`: passed; the three-layer decision, QuickJS capability requirements, and staged S07 context were verified.
- `sed` inspection of `docs/implementation/SLICES.md`, `docs/implementation/slices/quickjs-module-extraction/*`, and `docs/implementation/slices/kvstore-quickjs/*`: passed; prior extraction and adapter lifecycle findings were checked as claims against the current tree.
- `rg --files -g 'AGENTS.md' -g 'CLAUDE.md' ...`: passed; only root `AGENTS.md` applies to the touched package paths; no nested package guidance was found.
- `git status --short`, `git branch --show-current`, and `git log -8 --oneline --decorate`: passed; branch is `feat/quickjs-standalone-subproject`, current commit is `d47b9b9 refactor(quickjs): extract reusable module`, and the slice directory is the only pre-existing untracked path.
- `sed`/`rg` inspection of `kvstore/build.zig`, `kvstore/build.zig.zon`, `kvstore/src/root.zig`, `kvstore/src/async.zig`, `kvstore/src/quickjs.zig`, `kvstore/src/quickjs_test.zig`, `kvstore/quickjs/src/root.zig`, its C shim, package READMEs, and the root `build.zig`: passed; current dependency edges and test targets were verified.
- `zig version`: not run in this planning session; predecessor evidence reports `0.16.0`, so later roles must report their observed compiler.
- `cd quickjs && zig build test`: not run; the root-level package does not exist yet.
- `cd kvstore && zig build test`: not run; this planning pass did not change the current package and does not claim post-change core independence.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: not run after these plan edits; coding/testing/review must run the docs gate.

## Findings

- The current tree already contains the reusable FFI under `kvstore/quickjs`, but it is not a standalone subproject: it has no `build.zig`/`build.zig.zon`, and its parent `kvstore/build.zig` owns QuickJS-ng, the C shim, FFI tests, adapter tests, and the example target.
- The adapter remains `kvstore/src/quickjs.zig` and imports `kvstore_async`, `kvstore`, and the intermediate `quickjs` module. Moving it with the standalone FFI keeps the QuickJS package self-contained and leaves the core package's public module boundaries unchanged.
- `kvstore/src/root.zig` and `kvstore/src/async.zig` do not import QuickJS in source; the remaining coupling is build-manifest/test wiring. Removing the QuickJS option and dependency from `kvstore/build.zig`/`.zon` is therefore a focused graph correction, not a storage behavior change.
- The existing QuickJS tests already cover the important failure/resource cases: rejected host posts, accepted-completion cancellation, queue/worker shutdown, finalization/GC, owner storage lifetime, binary keys, malformed scans, quota denial, repeated teardown, and the example transcript. The coding role should move or split these tests without weakening them.
- The root application `build.zig` is a separate tagline server package and has no current kvstore/QuickJS integration. It is excluded from this slice; only the root-level `quickjs/` subproject is added.
- This is correctly sized as one slice because package relocation, adapter relocation, manifest rewiring, and independent tests are one dependency-boundary change. Splitting them would leave a temporarily coupled or untestable intermediate state.
- No message from the slice owner was received during this session.

## Limitations

- No implementation or behavior was changed or verified by this planning session. The standalone package layout, local dependency syntax, QuickJS package fetch, moved tests, core-only build, and docs gate remain for later roles.
- The exact root package name and source filenames are not prescribed. The plan requires a root-level `quickjs/` directory because that is the explicit objective, but coding may choose minimal internal filenames and must document them.
- The compiler target in ADR-002 is Zig 0.17, while predecessor evidence used Zig 0.16.0. Later roles must not claim 0.17 compatibility without observing it.
- No system QuickJS installation is assumed. The standalone package must pin/reproduce QuickJS-ng through its own manifest; core builds must not need those headers or C sources.
- The UI gate does not apply because no `ui/` path is in scope.

## Next handoff

The coding role should create the root-level `quickjs` package first, move the reusable FFI/shim, adapter, tests, and example, and make its manifest consume local `../kvstore` modules while keeping one QuickJS C translation. Then remove QuickJS dependency/build/test wiring from `kvstore`, update both READMEs, and run the independent package/core targets twice with isolated caches. Testing should verify Promise and lifecycle parity plus the acyclic source/build boundary; architecture review should inspect package ownership, local dependency direction, one shared C API, and shutdown/resource ordering. Both later roles must run the docs gate and report the actual Zig version.
