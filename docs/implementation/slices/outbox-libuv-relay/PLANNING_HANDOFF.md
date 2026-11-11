RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-libuv-relay/slice.md`
- `docs/implementation/slices/outbox-libuv-relay/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation were edited.

## Requirement mapping

- `ADR-003 libuv integration,slice 5`: The plan maps the requirement to the
  ADR decision/storage-model relay flow and the implementation queue. It gives
  `src/app/outbox/relay.zig` ownership of worker-side recovery, bounded claim,
  synchronous publication, and fenced acknowledgement; `src/lib/uv.zig`
  owns only the reusable async handle; and `src/app/server.zig` is limited to
  lifecycle composition. The observable gate requires wake-triggered and
  timer-triggered delivery, distinct worker/event-loop execution, and a live
  loop heartbeat during deliberately slow synchronous work.

## Commands and results

- `sed -n '1,240p' AGENTS.md`: passed; repository layering, DB ownership,
  libuv composition, lifecycle, verification, and slice-role rules were read.
- `sed -n '1,260p' .agents/skills/dokku/SKILL.md; sed -n '1,320p' .agents/skills/slicer/SKILL.md`:
  passed; documentation memory, docs gate, role scope, handoff, and sizing
  rules were read.
- `sed -n '1,240p' docs/README.md; sed -n '1,240p' docs/memory/README.md`:
  passed; the documentation indexes were read and the memory index is empty.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-003 libuv outbox relay slice 5'`:
  passed; it located the ADR-003 queue entry. The ADR and
  `docs/implementation/SLICES.md` were then read directly.
- Read the current slice scaffold and all predecessor outbox plans/handoffs:
  passed; verified the current repository claim/lease API, transport result
  contract, and that no relay implementation exists.
- Read `src/lib/uv.zig`, `src/cshim/lw_uv.{h,c}`, `build.zig`,
  `src/app/server.zig`, `src/app.zig`, `src/lib/db.zig`,
  `src/lib/db/sqlite/storage.zig`, `src/app/repository/impl/outbox_repository.zig`,
  `src/app/outbox/transport.zig`, `src/test_root.zig`, and `Makefile`:
  passed; verified timers already exist, async is not wrapped, repository and
  transport work is synchronous, the DB wrapper is mutex-backed, and server
  shutdown drains closed libuv handles.
- `git branch --show-current; git status --short; git log --oneline --decorate -12`:
  passed; observed `feat/outbox-libuv-relay` at the transport-adapter commit
  with only the requested untracked slice directory.

## Findings

- The existing `src/lib/uv.zig` exposes `Timer`, but no `uv_async_t` wrapper;
  the smallest reusable lib change is an async handle with init/send/close and
  a close callback. Direct application policy must remain in `src/app`.
- The existing outbox repository and transports are synchronous and already
  provide the exact worker operations needed: recover, bounded claim, publish
  outside the claim transaction, and conditional acknowledgement with the
  stable event/token pair.
- A single worker thread is sufficient and keeps SQLite and synchronous
  transport work away from the event loop. Timer and async callbacks should
  only signal a coalesced worker condition; they must never touch SQLite or
  network code. The worker can use the mutex-backed application `Db`, provided
  relay stop/join precedes `App.deinit`.
- Wakeups and periodic scans are inseparable in this slice because both feed
  the same worker state machine, and lifecycle/responsiveness tests must cover
  their shared ownership. No split is proposed.

## Limitations

- Planning did not implement or run Zig tests, host CI, or the docs gate. The
  coding/testing/review roles must report observed output for every gate.
- Exact async API shape, relay defaults, worker signaling primitive, shutdown
  policy, and whether the server composition root starts the relay remain
  coding choices constrained by ADR-003 and the plan. Any choice that changes
  database ownership or requires a second connection must be surfaced as a
  blocker rather than silently expanding scope.
- No new guide/reference/ADR is planned because the ADR and implementation
  queue are the authoritative sources; source comments are sufficient unless
  the relay API becomes a reusable public boundary.
- No UI paths are in scope, so `cd ui && npm test` does not apply.

## Next handoff

The coding role should implement only the planned application relay, minimal
libuv async resource wrapper, composition-root lifecycle wiring if safe, and
focused local tests. It must keep timer/async callbacks signaling-only, put
all repository and synchronous transport work on the worker thread, preserve
claim/publish/conditional-ack ordering, make stop/join/close idempotent and
leak-free, and record exact defaults plus focused/full host and dokku check
results in its handoff.
