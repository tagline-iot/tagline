RESULT: changes_requested

## Session

Architecture review role, correction pass 15 of 20, Codex/GPT-5, 2026-11-13,
Europe/Vilnius. Used the project-local `.agents/skills/dokku/SKILL.md`; the
nonexistent system dokku path was not read. Reviewed `AGENTS.md`, the local
dokku skill, the slice plan, all earlier handoffs and gates for this slice,
the complete diff from `1e2237e540e4ca7b58b75303859c05043c7f87a1`,
`docs/adr/0002-sqlite-kvstore.md`, `docs/adr/0003-transactional-outbox.md`,
`docs/adr/0004-pigeon-lns-zig-rewrite.md`, and
`pigeon-lns-zig-rewrite/ADR-001-zig.md`.

## Changed paths

- `docs/implementation/slices/z1-runtime-storage-contracts/ARCHITECTURE_HANDOFF.md`
  — this handoff only.

No production code, tests, or other documentation were edited by this role.

## Requirement mapping

- **ADR-0004 §Z1; ADR-0004 invariants 3/4; LUA-ACTOR; FIX-TENANTS**: The
  reviewed actor/application shell provides copied tenant-aware envelopes,
  bounded admission and mailbox limits, ownership/generation fencing,
  startup-failure cleanup, handler failure/recovery hooks, stop/join cleanup,
  and restart-oriented persistence. `src/app.zig:22-78` composes the database,
  KV adapter, ZeroMQ context, and actor system without starting a Pigeon,
  Semtech, LoRaWAN, MQTT, or management listener. Actor/application tests and
  the focused and full host checks passed.
- **ADR-0004 KV practices 1–9; ADR-0004 invariants 3/4; ADR-0002;
  FIX-DURABLE; FIX-TENANTS**: The reviewed KV boundary and application
  repositories provide typed/versioned tenant-aware records, bounded reads,
  revisions/CAS, explicit indexes, migrations, rollback, same-connection
  locking, and reopen durability. `src/app.zig:27-37` attaches the KV adapter
  to the application SQLite handle with the database access lock. KV,
  migration, transaction, recovery, and application tests passed according to
  the testing handoff and the rerun host checks.
- **ADR-0003; LUA-OUTBOX; FIX-DURABLE; FIX-TENANTS**: The current transaction
  API supports committing typed state and an outbox enqueue together, and the
  existing relay foundation covers bounded claims, leases/fencing,
  acknowledgement, retry/dead-letter, retention/replay, backpressure, and
  restart recovery. Same-connection, fault, serialization, and relay tests
  passed according to the testing handoff. However, the plan explicitly assigns
  complete transactional-outbox qualification to the separate proposed
  `z1-transactional-outbox` slice, so this umbrella cannot be certified
  complete.

## Commands and results

- `git status --short` — showed the expected live slice implementation and
  handoff artifacts; no unrelated architecture-review edits.
- `git branch --show-current` — `feat/z1-runtime-storage-contracts`.
- `git worktree list` — this checkout is the only listed worktree for the
  branch.
- `git diff --stat 1e2237e540e4ca7b58b75303859c05043c7f87a1` and
  `git diff --name-only 1e2237e540e4ca7b58b75303859c05043c7f87a1` — inspected
  the complete live change, including actor, database/KV, migrations,
  repositories, transactions, application composition, and sibling-slice
  documentation.
- `git diff --check 1e2237e540e4ca7b58b75303859c05043c7f87a1` — exited 0.
- `make tagline-host-test TAGLINE_TEST_FILTER='actor|application|kv|migration|transaction|outbox|relay'` — exited 0.
- `make tagline-host-ci` — exited 0; formatting, host build, and complete
  host tests passed.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`
  — exited 0: `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `cd ui && npm test` — not applicable; no changed path is under `ui/`.

## Findings

- **Blocking — umbrella slice remains contradictory and incomplete**
  (`docs/implementation/slices/z1-runtime-storage-contracts/slice.md:65-79`).
  The objective and requirement list cover actor shell, typed KV, and
  transactional outbox, while the same plan records actor and KV as completed
  sibling slices and says complete outbox qualification belongs to the separate
  proposed `z1-transactional-outbox` slice. Resolve the owner-level scope
  before passing: close this coordination umbrella if the sibling slices are
  the intended completion, or create/queue the bounded outbox slice and review
  that work there. Do not mark this umbrella complete while its own remaining
  limitations state that required work remains elsewhere.

No additional actor, KV, migration, lifecycle, resource-limit,
same-connection, outbox, or ingress architecture defect was reproduced in this
pass.

## Limitations

- No external Lua execution or parity claim was made; the checked-in ADRs and
  parity/slice documentation were used as the available specification.
- No OS-level disk-full or SQLite busy/locked fault was induced; deterministic
  fault hooks and recovery tests are the observed substitutes.
- No Pigeon, Semtech, LoRaWAN, MQTT, or management ingress was added or
  exercised by this slice.
- No `ui/` paths changed, so the UI gate does not apply.

## Next handoff

The slice owner must resolve the umbrella-versus-split decision in `slice.md`.
If actor and typed-KV sibling slices are the intended completion, close this
coordination umbrella. If the umbrella remains active, create and queue
`z1-transactional-outbox` and review it as its own bounded slice, then rerun
the relevant gates. No production-code or test correction is indicated by the
current evidence.
