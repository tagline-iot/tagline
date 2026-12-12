# Implementation slice: kvstore-quickjs-examples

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

Add executable QuickJS integration examples and tests that run JavaScript storage code, await Promise operations, capture console.log output, and assert the printed results.

## Requirement IDs

ADR-002 §7,QuickJS integration examples

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §7 | [ADR-002](../../../adr/0002-sqlite-kvstore.md) Decision: QuickJS is a capability-scoped adapter exposing Promise-based collections; QuickJS must not receive arbitrary SQL or SQLite handles. The ADR has no literal §7 heading, so this narrative decision is the operative source. | Keep the existing public surface in `kvstore/src/quickjs.zig` and build the example through `Runtime.collection()` over `AsyncStore`; do not add a second storage API or expose SQLite. | The integration runner executes JavaScript against a host-created collection and verifies storage results through the JS API, while a boundary review confirms the example has no SQL/SQLite access. | A repeated focused example run completes successfully and its assertions prove all storage calls use the capability-scoped Promise API. |
| QuickJS integration examples | Slice objective and the existing public contract in [`kvstore/README.md`](../../../kvstore/README.md#quickjs-collections): `put`, `get`, `delete`, and `scan` return native Promises, and completions must be pumped/delivered on the runtime owner thread. | Add checked-in JavaScript example source under `kvstore/examples/` and a small Zig host runner/test under `kvstore/src/` that installs the collection and a `console.log` sink, evaluates the script, pumps host completions and pending Promise jobs, and reports captured lines. Update `kvstore/build.zig` and the README run instructions as needed. | Execute the example scripts in the real QuickJS engine; await storage operations in JavaScript; capture `console.log` arguments in order; assert the exact printed output and final storage behavior from Zig. Include JSON values, deletion/missing-value behavior, and a scan so the example exercises the documented API rather than a mock. | `cd kvstore && zig build quickjs-example-test` runs the example script(s) and passes only when JavaScript reaches completion and the expected log transcript matches exactly. |

## Scope

### Included

- A standalone, checked-in QuickJS JavaScript example demonstrating a
  capability-bound collection, `await` on Promise-returning storage methods,
  JSON values, scan/delete behavior, and deterministic `console.log` output.
- A reusable test-only/example host harness that creates the existing
  `AsyncStore`, QuickJS runtime/context, and host-issued collection; routes
  console output into owned test storage; pumps posted completions and pending
  QuickJS jobs; and asserts the script's printed transcript.
- Build wiring for an explicit example test step, with the existing package
  tests still included in the normal `zig build test` step.
- README instructions and the exact example API/output contract needed for a
  developer to run or adapt the example.

### Excluded

- Changes to `kvstore/src/quickjs.zig`, `kvstore/src/async.zig`, SQLite schema,
  capability authorization, quota policy, Promise semantics, or lifecycle
  ownership. The example consumes the S07/S08 APIs as they exist.
- A production JavaScript host, libuv event-loop integration, arbitrary script
  loading, a CLI shell, or a general-purpose console/logging framework. The
  harness is bounded to deterministic integration coverage.
- New storage operations, protocol integrations, cross-tenant policy, and
  benchmark/recovery coverage. Binary/GC/shutdown edge cases remain covered by
  the predecessor QuickJS tests rather than duplicated in the example.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | not applicable; no `ui/` paths changed |
| Focused behavior | always | `cd kvstore && zig build quickjs-example-test --global-cache-dir /tmp/tagline-kvstore-quickjs-examples-testing5-a --summary all`, repeat with a separate cache, then `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-quickjs-examples-testing5-full --summary all`; also run `zig fmt --check src/*.zig build.zig build.zig.zon`, `git diff --check`, and `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`. | pass: independently observed 3/3 example tests on both cache runs, 49/49 full tests, clean format/diff checks, and dokku `errors: 0`, `warnings: 0`, `ok: true`. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `errors: 0`, `warnings: 0`, `ok: true`. |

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

- JavaScript parse/evaluation errors and rejected storage Promises must fail the
  example test with the script/source context; the harness must not treat an
  unfulfilled Promise as success or spin forever when the host poster rejects.
- The host must drain posted completions and execute pending QuickJS jobs until
  every awaited operation settles. It must preserve console line order and
  distinguish `undefined`/missing values from strings or JSON objects when
  formatting output.
- Temporary database, QuickJS context/runtime, collection value, captured log
  buffers, and completion queues must be released on success and every failing
  path. The runner must follow the documented owner order (`Runtime.close`,
  deliver/cancel completions, join/deinit the async store, then free QuickJS
  state) without calling JS after runtime teardown.
- A script may be evaluated more than once or the example test may run twice;
  each run must use isolated temporary storage and fresh captured output. A
  missing key and deletion of an existing key should produce deterministic
  results rather than relying on prior database state.
- `console.log` arguments should be copied while the JS values are live; the
  sink must not retain borrowed QuickJS strings or pointers after a callback.
- The example must not bypass the collection object with SQL, SQLite C symbols,
  or a script-controlled tenant/collection lookup. Any source-boundary check
  should be limited to the new example/runner and preserve the existing adapter
  boundary.

## Remaining limitations

- ADR-002's supplied “§7” reference is not a literal heading. This plan maps it
  to the ADR Decision statements about a capability-scoped, Promise-based
  QuickJS adapter, consistent with the predecessor QuickJS slice.
- The exact example filename, transcript formatting, and whether the runner is
  a test-only executable or a named build step are implementation details. The
  coding role should choose the smallest stable shape that supports checked-in
  scripts and exact assertions; it must document the choice in the README.
- The current package targets Zig 0.16.0 in `build.zig.zon`, while ADR-002
  targets Zig 0.17. Record the compiler actually used and do not claim
  cross-version compatibility without testing it.
- The UI test gate does not apply because this slice changes no `ui/` paths.

## Slice sizing

This is one reviewable slice. The example script, QuickJS host harness, console
capture, Promise/job pump, and build/documentation wiring are one end-to-end
integration seam; splitting the runner from the script would leave no useful
executable acceptance test. Storage binding semantics and policy changes are
explicitly excluded and already belong to the predecessor/follow-on slices.
