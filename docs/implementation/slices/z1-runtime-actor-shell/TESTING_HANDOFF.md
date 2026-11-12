RESULT: pass

## Session

Independent testing role, correction pass 7 of 10, Codex (GPT-5), 2026-11-12,
Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z1-runtime-actor-shell/TESTING_HANDOFF.md`

No tests, fixtures, helpers, or production files were changed. The existing
actor/application tests were independently rerun against the live correction.

## Requirement mapping

- **ADR-0004 §Z1; ADR-0004 invariants 3/4**: The live diff and focused tests
  show bounded nonblocking admission, copied message delivery, per-operation
  caller-owned PUSH sockets, startup-failure cleanup, worker joining,
  generation fencing, restart/reload hooks, application ownership, and
  deterministic shutdown. The normal-stop and concurrent-sender tests observe
  zero worker/PUSH-socket ownership at their cleanup boundaries. Focused tests
  passed twice and full host CI passed.
- **LUA-ACTOR**: Invalid envelopes and limits, actor-limit exhaustion, copied
  payloads, reserved shutdown capacity, callback failure, reload/restart hooks,
  concurrent senders, stop/join, repeated system deinit, reconstruction, and
  malformed-envelope cleanup are covered by the actor tests. The focused suite
  passed twice.
- **ADR-0004 invariants 3/4; FIX-TENANTS**: Tenant identity is mandatory and
  bounded; tenant mismatch is rejected before admission; equal actor keys in
  different tenants receive distinct identities; stale PIDs are rejected after
  reconstruction; and reload callbacks receive the original tenant and
  `message_id`. The corresponding focused tests passed.
- **No Pigeon traffic**: Inspection of the live diff and `src/app/server.zig`
  found no new Pigeon, Semtech, LoRaWAN, or management listener/route. The
  application shell owns actors without binding a protocol endpoint.

## Commands and results

- Read `AGENTS.md`, docs indexes, the slice plan, all earlier handoffs,
  ADR-0004, and the live diff against
  `057f5d81a07d68277abc3d6381ac71a2338ec21c`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='actor|application owns|tenant-aware|restart|shutdown|admission|maximum accepted|stale pid'`: passed, exit 0.
- Same focused command repeated independently: passed, exit 0.
- `make tagline-host-ci`: passed, exit 0; formatting, host build, and the
  complete host test suite passed.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed, exit 0, `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check 057f5d81a07d68277abc3d6381ac71a2338ec21c`: passed, exit 0.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/z1-runtime-actor-shell/TESTING_HANDOFF.md`:
  passed, reported `RESULT: pass`.

## Findings

- The correction resolves the prior shared-PUSH-socket finding: `send`,
  `stop`, and partial-startup cleanup use a fresh caller-thread-owned PUSH
  socket, with atomic resource accounting and concurrent-sender coverage.
- No missing requirement behavior or test gap was found that could be added
  within the testing role without modifying production code.

## Limitations

- OS-level libzmq allocation failures and automatic supervisor recreation are
  not dynamically simulated; the injected startup seam exercises owned
  cleanup boundaries.
- The external `pigeon-lns-zig-rewrite` and `pigeon-lns-lua` source trees named
  by the plan are not present in this checkout; validation used the checked-in
  ADR, slice plan, parity ledger, and live implementation.
- Durable tenant/device repositories, Pigeon/Semtech/LoRaWAN ingress, and
  protocol behavior remain outside this slice.
- No `ui/` paths changed, so `cd ui && npm test` does not apply.

## Next handoff

Architecture review should independently confirm the per-operation PUSH socket
ownership, atomic cleanup accounting, deterministic shutdown ordering, and
absence of new Pigeon traffic. All testing and documentation gates observed in
this pass are passing.
