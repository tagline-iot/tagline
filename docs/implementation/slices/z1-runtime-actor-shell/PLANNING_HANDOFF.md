RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-12,
Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z1-runtime-actor-shell/slice.md`
- `docs/implementation/slices/z1-runtime-actor-shell/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation was edited.

## Requirement mapping

- `ADR-0004 §Z1; ADR-0004 invariants 3/4`: The plan limits this slice to the
  application-ready actor shell: bounded admission, lifecycle cleanup,
  restart/reload hooks, durable-state delegation, and a no-Pigeon-traffic
  composition boundary. The owning code is the existing actor primitive plus
  App/application composition; tests cover startup failure, shutdown joins,
  restart hooks, and no listener creation. Sources checked:
  `docs/adr/0004-pigeon-lns-zig-rewrite.md`,
  `pigeon-lns-zig-rewrite/ADR-001-zig.md` §Decision, §Invariants, and the Z1
  row, the parent Z1 split plan, and `src/lib/actor/actor.zig`/`src/app.zig`.
- `LUA-ACTOR`: The plan translates the Lua actor boundary into Zig checks for
  bounded queues, copied messages, typed envelope rejection, failure hooks,
  restart/drain behavior, and deterministic ownership cleanup. Sources
  checked: `pigeon-lns-lua/docs/lorawan/implementation/areas/actor-runtime.md`
  (ACT-001, ACT-003–018, ACT-021–022),
  `pigeon-lns-lua/lib/actor/message.lua`, `mailbox.lua`, `system.lua`,
  `tenant_supervisor.lua`, `worker_lifecycle.lua`, and the actor-focused Lua
  tests; current Zig source/test registration is in
  `src/lib/actor/actor.zig` and `src/test_root.zig`.
- `ADR-0004 invariants 3/4; FIX-TENANTS`: The plan requires mandatory tenant
  identity, tenant-scoped actor addressing, mismatch rejection, collision
  isolation at the shell boundary, and preservation of tenant/message identity
  through retry/restart hooks. It explicitly defers repository-level
  DevAddr/session lookup to the next typed tenant/repository slice. Sources
  checked: ADR-001 invariants 3–4, Z0
  `docs/implementation/slices/z0-baseline-fixtures/PARITY_LEDGER.md` rows
  `TENANTS-001`, `TENANTS-002`, `DURABLE-001`–`003`, and Lua
  `lib/actor/actor_key.lua`/`durable_identity.lua`.
- `FIX-TENANTS` negative/restart evidence: The plan names invalid tenant,
  same-resource/different-tenant, malformed-envelope, queue-full, callback
  failure, and reconstructed-shell cases as focused acceptance scenarios.
  Evidence source: Z0 discovery/ledger and the existing Zig actor test
  (`zeroMQ actors receive tenant-aware messages and stop`).

## Commands and results

- `sed -n '1,260p' AGENTS.md`: passed; read repository layering, actor
  ownership, cleanup, verification, and role-scope instructions.
- `sed -n '1,260p' .agents/skills/dokku/SKILL.md` and
  `sed -n '1,320p' .agents/skills/slicer/SKILL.md`: passed; read the required
  documentation and planning-role procedures.
- `sed -n '1,220p' docs/README.md; sed -n '1,220p'
  docs/memory/README.md`: passed; docs routing and the empty memory index were
  read before planning.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'Z1 actor tenant Lua admission restart shutdown Pigeon'`:
  returned the rewrite queue; the authoritative ADR/ticket/source documents
  were then inspected directly.
- `git status --short; git branch --show-current; git worktree list`: passed;
  observed branch `feat/z1-runtime-actor-shell`, this checkout only, and the
  pre-existing untracked slice directory.
- `rg --files src` and targeted `rg` searches: passed; confirmed the current
  actor implementation, App/Server composition, test root, Lua actor seams,
  and absence of folder-local `AGENTS.md`/`CLAUDE.md` guidance.
- `sed`/`rg` inspection of `src/lib/actor/actor.zig`, `src/app.zig`,
  `src/app/server.zig`, `src/lib/zeromq.zig`, `src/test_root.zig`, Makefile,
  build.zig, the Lua actor runtime docs/modules/tests, ADR-0004/ADR-001, and
  Z0 discovery/ledger: passed; these observations are reflected in the plan.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed after the plan and handoff edits with
  `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/z1-runtime-actor-shell/PLANNING_HANDOFF.md`:
  passed with `RESULT: pass`.
- `git diff --check`: passed; only the intended untracked slice directory is
  present in `git status --short`.
- No Zig build or tests were run: this is a planning-only role and it may not
  implement or validate the production change.

## Findings

- The parent `z1-runtime-storage-contracts` plan already proposed exactly this
  split into `z1-runtime-actor-shell`, `z1-typed-kv-contracts`, and
  `z1-transactional-outbox`; this slice is small enough for one review and no
  further split is proposed.
- `src/lib/actor/actor.zig` currently has fixed HWM constants, blocking sends,
  no application admission result, no restart hook, and a no-op message-free
  path; the plan calls these out as implementation gaps rather than accepted
  guarantees.
- `src/app.zig` owns a ZeroMQ context but does not yet own an actor system, and
  `src/app/server.zig` starts existing UDP/MQTT/HTTP listeners. The coding role
  must establish actor ownership and cleanup without adding Pigeon ingress or
  coupling lib code to application routes.
- Lua is the behavioral reference, but this shell slice cannot establish
  durable repository tenant resolution. The plan therefore requires injected
  reload hooks and shell-level tenant namespace checks while deferring actual
  domain state to the next slices.
- Existing architecture/reference indexes contain no actor-runtime page for
  this repository. ADR-0004 and the Lua actor-runtime page are sufficient
  sources; no new docs page is required unless coding exposes a reusable public
  contract.

## Limitations

- Exact Zig API names, capacity values, reserved control quota, overflow
  result, drain deadline, and restart-hook policy are design choices left to
  coding within the acceptance constraints. They must be recorded with test
  evidence and not expanded into a full supervisor or durable recovery system.
- The Z0 parity ledger records tenant normalization and repository lookup gaps;
  this plan deliberately does not claim full `FIX-TENANTS` parity.
- The current shell's existing health UDP behavior is not redefined here. The
  no-traffic gate means no new Semtech/LoRaWAN/Pigeon actor ingress is added or
  accepted by the actor shell.

## Next handoff

The coding role should implement only the plan: bounded copied tenant-aware
actor envelopes/admission, application lifecycle ownership, failure/restart
hooks, deterministic drain/stop/deinit, and focused tests. It must preserve
lib/application layering, use explicit cleanup on every partial initialization
path, prove caller-buffer mutation cannot affect delivery, test tenant mismatch
and cross-tenant address separation, and keep Pigeon traffic disabled. It must
choose and document exact bounds/API policy, run the focused host tests twice,
run `make tagline-host-ci`, and run `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`.
