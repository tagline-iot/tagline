RESULT: pass

## Session

Architecture review role, correction pass 7 of 10, Codex (GPT-5),
2026-11-12, Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z1-runtime-actor-shell/ARCHITECTURE_HANDOFF.md`
- `docs/implementation/slices/z1-runtime-actor-shell/slice.md`

The production diff under review contains the coding changes in
`src/lib/actor/actor.zig`, `src/lib/zeromq.zig`, and `src/app.zig`; this role
did not modify production code or tests. The slice plan was updated to remove
the stale shared-PUSH-socket limitation and record the passed state.

## Requirement mapping

- **ADR-0004 §Z1; ADR-0004 invariants 3/4**: `System` provides bounded
  admission, copied wire envelopes, startup-failure cleanup, worker joins,
  generation fencing, failure/reload/restart hooks, and deterministic
  shutdown. `App` owns the actor system and deinitializes it before the
  database and application ZeroMQ context. Evidence: focused actor and App
  tests, full host CI, and direct review of the live diff.
- **LUA-ACTOR**: Envelope validation rejects malformed/unsupported input
  before admission; ordinary sends use nonblocking admission with a reserved
  stop slot; callback failures invoke configured hooks; decoded fields are
  allocator-owned through callback delivery; per-operation PUSH sockets are
  caller-thread-owned and closed deterministically. Evidence: actor tests for
  invalid limits, copied payloads, admission, callback failure, reload,
  startup cleanup, concurrent senders, stop/join, and repeated deinit.
- **ADR-0004 invariants 3/4; FIX-TENANTS**: Tenant and actor-key identifiers
  are mandatory and bounded, are copied into actor-owned identity, are checked
  against every message, and are carried through reload callbacks with the
  original `message_id`. Generation fencing rejects stale PIDs after system
  reconstruction; equal actor keys in separate tenants receive distinct
  actor identities. Evidence: tenant mismatch, tenant-scoped identity,
  reload identity, stale PID, and envelope-limit tests.
- **No Pigeon traffic**: The App composition test starts the actor shell only;
  the live diff adds no Pigeon, Semtech, LoRaWAN, or management listener or
  route. Evidence: source inspection of `src/app/server.zig` and the live
  diff.

## Commands and results

- `sed`/`rg` inspection of `AGENTS.md`, the docs indexes, the slice plan, all
  prior handoffs, the live tree, ADR-0004/ADR-001, and the parity ledger:
  passed.
- `git status --short && git branch --show-current && git diff --stat 057f5d81a07d68277abc3d6381ac71a2338ec21c`: observed branch
  `feat/z1-runtime-actor-shell`; live production diff is limited to the
  actor, ZeroMQ, and App paths plus the slice documentation.
- `make tagline-host-test TAGLINE_TEST_FILTER='actor|application owns|tenant-aware|restart|shutdown|admission|maximum accepted|stale pid'`: passed, exit 0.
- `make tagline-host-ci`: passed, exit 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed, exit 0, `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check 057f5d81a07d68277abc3d6381ac71a2338ec21c`: passed, exit 0.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/z1-runtime-actor-shell/CODING_HANDOFF.md && /Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/z1-runtime-actor-shell/TESTING_HANDOFF.md`: both reported `RESULT: pass`.

## Findings

No blocking or follow-up architecture findings remain. The prior blocking
finding about a shared actor-owned PUSH socket is resolved: `send`, `stop`,
and partial-startup cleanup create a fresh PUSH socket for the calling
operation, and the concurrent-sender test observes zero outstanding PUSH
ownership after joining all senders.

## Limitations

- Automatic supervisor recreation, restart intensity/quarantine, durable
  repositories, and protocol ingress remain intentionally deferred.
- The external Lua source tree referenced by the plan is not present in this
  checkout; review used the checked-in ADR, parity ledger, handoffs, and live
  implementation. No claim of external Lua execution was made.
- No `ui/` paths changed, so `cd ui && npm test` does not apply.

## Next handoff

The slice owner may review the passed branch. Before merge, retain the
per-operation PUSH ownership, atomic admission bound, tenant/generation
checks, and no-Pigeon-traffic boundary; later slices must add durable tenant
repositories and protocol behavior without moving those policies into the
reusable transport layer.
