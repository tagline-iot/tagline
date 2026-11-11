RESULT: pass

## Session

Coding role, correction pass 2 of 10, Codex, 2026-11-11.

## Changed paths

- `src/lib/db/sqlite/storage.zig`
- `src/lib/db.zig`
- `src/app/outbox/relay_test.zig`
- `docs/implementation/slices/outbox-fault-tests/CODING_HANDOFF.md`

## Requirement mapping

- `ADR-003 Fault tests,slice 8`: Added a deterministic commit fault hook to
  the SQLite transaction wrapper, inert for normal `Transaction.commit` calls;
  injected commit failure rolls back and releases the connection. Relay tests
  cover before-publish restart recovery, injected before-commit rollback,
  successful after-commit persistence across reopen, and the
  transport-acknowledgement/delivered-update gap. The idempotent recorder
  requires repeated publications to preserve both `event_id` and binary
  payload, and existing repository stale-token tests remain in the focused
  suite.

## Commands and results

- `zig fmt src/lib/db.zig src/lib/db/sqlite/storage.zig src/app/outbox/relay_test.zig`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='outbox fault|outbox crash|outbox restart|outbox duplicate|outbox stale|outbox idempot'`: passed twice, exit 0.
- `ZIG_LOCAL_CACHE_DIR=.zig-local-cache ZIG_GLOBAL_CACHE_DIR=.zig-global-cache sh -c 'cd kvstore && zig build test'`: passed, exit 0.
- `make tagline-host-ci`: passed, exit 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check`: passed, exit 0.

## Findings

- Resolved the architecture finding that the prior commit test did not inject
  a fault: `commitWithFault` invokes the test hook immediately before COMMIT,
  rolls back on `FaultInjected`, and the test asserts the row is absent.
- Resolved the cleanup finding by scoping the initial app and claimed event in
  the before-publish test, and likewise scoping the manually stopped apps and
  owned batches in the commit and acknowledgement tests with immediate defers.
- No schema, relay ordering, transport protocol, or retry behavior changed.

## Limitations

- Controlled close/reopen tests model durable state-machine interruption; they
  do not prove OS power loss, process-kill behavior, or real broker
  acknowledgement semantics.
- The fault seam is a narrow transaction helper for deterministic tests;
  ordinary callers remain on `commit`, which never invokes a hook. No UI paths
  apply, so `cd ui && npm test` was not run.

## Next handoff

The testing role should independently inspect the transaction hook and cleanup
scopes, rerun the focused relay filter and full host/kvstore checks, and
confirm duplicate publications preserve ID and payload. Architecture review
should verify the hook remains inert on normal commits and that claim ->
publish outside transaction -> fenced delivered update ordering is unchanged.
