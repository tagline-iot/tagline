RESULT: changes_requested

## Session

Independent testing role, correction pass 15 of 20, Codex/GPT-5, 2026-11-13,
Europe/Vilnius. Used the project-local `.agents/skills/dokku/SKILL.md`; the
nonexistent system dokku path was not read.

## Changed paths

- `docs/implementation/slices/z1-runtime-storage-contracts/TESTING_HANDOFF.md`
  — this handoff only.

No tests, fixtures, or test helpers were changed. Existing tests cover the
requested behavior; no failing production behavior was reproduced.

## Requirement mapping

- **ADR-0004 §Z1; ADR-0004 invariants 3/4; LUA-ACTOR; FIX-TENANTS**: Actor
  tests cover copied tenant-aware envelopes, bounded admission and overflow,
  invalid/oversized input, reserved shutdown capacity, handler failure and
  reload recovery, generation fencing, startup cleanup, stop/join, repeated
  deinitialization, concurrent sender ownership cleanup, and restart
  persistence. `src/app.zig` composes the shell without binding a Pigeon
  listener. Focused tests and full host CI passed.
- **ADR-0004 KV practices 1–9; ADR-0004 invariants 3/4; ADR-0002;
  FIX-DURABLE; FIX-TENANTS**: KV and repository tests cover typed/versioned
  envelopes, tenant identity, binary payloads, bounded reads, revisions/CAS,
  explicit indexes and uniqueness, stale-index fail-closed behavior,
  malformed/unknown/mismatched/unsupported data, migration and rollback,
  commit faults, attached shared-connection lifecycle, and reopen durability.
  Focused host tests, standalone KV tests, recovery tests, and full host CI
  passed.
- **ADR-0003; LUA-OUTBOX; FIX-DURABLE; FIX-TENANTS**: Tests cover
  same-connection state/outbox atomicity, copied binary event identity,
  bounded claims, leases/fencing, acknowledgement/retry/dead-letter,
  retention/replay, backpressure, expired-lease recovery, transport failure,
  and restart/duplicate-publish recovery. Focused host tests and full host CI
  passed. The plan still assigns complete transactional-outbox qualification
  to the separate proposed `z1-transactional-outbox` slice.

## Commands and results

- `make tagline-host-test TAGLINE_TEST_FILTER='actor|application|kv|migration|transaction|outbox|relay'` — exited 0.
- `make tagline-host-test TAGLINE_TEST_FILTER='typed KV transaction rejects malformed|attached KV transaction serializes Db access on the shared connection|application typed state and outbox share one connection across reopen|maximum accepted frame is delivered and releases admission|concurrent senders use owned push sockets and clean them up|outbox crash after transport acknowledgement safely republishes duplicate'` — exited 0.
- `make tagline-host-ci` — exited 0; formatting, debug host build, and complete host tests passed.
- `zig build test` from `kvstore/` — exited 0.
- `zig build recovery-test` from `kvstore/` — exited 0; crash/restart, WAL replay, checkpoint, transaction rollback, migration failure, and commit fault passed.
- `zig fmt --check build.zig src kvstore/src/root.zig kvstore/src/root_test.zig` — exited 0.
- `git diff --check 1e2237e` — exited 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` — exited 0 with `{\"errors\":0,\"issues\":[],\"ok\":true,\"warnings\":0}`.
- `cd ui && npm test` — not applicable; no changed path is under `ui/`.

## Findings

- **Owner-level scope contradiction remains** in `slice.md`: the umbrella
  objective and requirement list include actor shell, typed KV, and
  transactional outbox, while the same plan records actor and KV as completed
  sibling slices and explicitly defers complete outbox qualification to the
  proposed `z1-transactional-outbox` slice. Resolve this by closing the
  coordination umbrella or creating/queuing and reviewing the bounded outbox
  slice. This is the only reason for `changes_requested`; no production defect
  or missing test was reproduced.
- The requested local Dokku skill path was used. The system path named in the
  earlier workflow text was not accessed because it does not exist.

## Limitations

- No external Lua execution or parity claim was made; validation used the
  checked-in ADRs, parity ledger, handoffs, and live implementation.
- No OS-level disk-full or SQLite busy/locked fault was induced; deterministic
  fault hooks and recovery tests are the observed substitutes.
- No Pigeon, Semtech, LoRaWAN, MQTT, or management ingress was added or
  exercised by this slice.
- No `ui/` paths changed, so the UI gate does not apply.

## Next handoff

The slice owner must resolve the umbrella-versus-split decision in `slice.md`.
If the actor and typed-KV sibling slices are the intended completion, close
this coordination umbrella. If the umbrella remains active, create and queue
`z1-transactional-outbox` and review it as its own bounded slice, then rerun
the relevant gates. No production-code or test correction is indicated by the
current evidence.
