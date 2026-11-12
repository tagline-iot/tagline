RESULT: pass

## Session

Coding role, correction pass 7 of 10, Codex (GPT-5), 2026-11-12,
Europe/Vilnius.

## Changed paths

- `src/lib/actor/actor.zig`
- `docs/implementation/slices/z1-runtime-actor-shell/CODING_HANDOFF.md`

`src/app.zig` and `src/lib/zeromq.zig` were pre-existing changes in the
checkout and were not modified in this pass.

## Requirement mapping

- **ADR-0004 §Z1; ADR-0004 invariants 3/4**: Resolved the architecture
  finding that actor PUSH sockets were shared across callers. Actor workers
  retain ownership of their PULL socket, while each `send`, `stop`, and
  partial-startup cleanup operation creates, uses, and closes a PUSH socket on
  its calling thread. Atomic resource accounting verifies transient PUSH
  sockets return to zero. Existing bounded admission, copied envelopes,
  generation fencing, restart hooks, and deterministic worker joining remain
  intact. Focused tests and full host CI passed.
- **LUA-ACTOR**: Preserved typed nonblocking admission and the reserved
  shutdown path while adding concurrent sender coverage. The new test starts
  eight sending threads, accepts only the documented `AdmissionFull` boundary,
  joins all senders, and verifies no PUSH socket remains owned before actor
  shutdown. Full host CI passed.
- **ADR-0004 invariants 3/4; FIX-TENANTS**: Tenant validation, tenant-scoped
  actor identity, mismatch rejection, stale-generation fencing, copied
  payloads, and reload identity are unchanged. The per-operation PUSH socket
  path carries the same encoded tenant-aware envelope and does not weaken the
  tenant checks.
- **No Pigeon traffic**: No protocol listener, route, or Pigeon/Semtech/
  LoRaWAN ingress was added. The application shell boundary remains unchanged.

## Commands and results

- `sed`/`rg` inspection of `AGENTS.md`, docs indexes, the slice plan, all
  prior handoffs, the live actor/application tree, and requirement references:
  passed.
- `zig fmt src/lib/actor/actor.zig`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='actor|concurrent senders|partial actor startup|normal stop releases worker ownership'`:
  passed, exit 0.
- `make tagline-host-ci`: passed, exit 0; formatting, host build, and the
  complete host test suite passed.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed, exit 0, `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check`: passed, exit 0.
- `git status --short`: showed only the expected pre-existing production
  changes plus the slice documentation directory; no unrelated tool output
  was left behind.

## Findings

- Architecture finding 1 is resolved: `Actor.sender` no longer exists, and
  `System.send`/`stop`/startup cleanup call `sendToActor`, which creates a
  caller-thread-owned PUSH socket and closes it with `defer`.
- PUSH resource accounting is atomic because sends may run concurrently.
- The focused suite and complete host suite passed in this correction pass.

## Limitations

- Automatic actor recreation, restart intensity/quarantine, metrics, durable
  repositories, and protocol ingress remain outside this slice.
- OS-level libzmq allocation failures are not dynamically simulated; the
  existing injected startup seam covers the actor's owned allocation and
  cleanup boundaries.
- Durable tenant/device repositories, Pigeon/Semtech/LoRaWAN ingress, and
  protocol behavior remain deferred to later slices.
- No `ui/` paths changed, so `cd ui && npm test` does not apply.

## Next handoff

The testing role should independently verify that all actor PUSH sockets are
per-operation and caller-owned, that concurrent sends leave atomic PUSH
resource accounting at zero, and that the existing bounded/admission,
shutdown, tenant, and no-Pigeon tests still pass. Architecture review should
confirm the shared-socket finding is resolved without changing envelope or
shutdown semantics.
