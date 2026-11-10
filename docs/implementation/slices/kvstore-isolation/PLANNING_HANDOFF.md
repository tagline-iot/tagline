RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-10.

## Changed paths

- `docs/implementation/slices/kvstore-isolation/slice.md`
- `docs/implementation/slices/kvstore-isolation/PLANNING_HANDOFF.md`

## Requirement mapping

- `ADR-002 §10`: ADR-002 has no literal numbered §10 heading. I mapped the
  supplied reference to its Decision/Consequences statements that QuickJS
  access is capability-scoped, tenant permissions are explicit and never
  implicitly shared, and QuickJS never receives SQL or SQLite handles. The
  owning boundary is `kvstore/src/quickjs.zig`, with only the smallest additive
  admission/accounting seam in `kvstore/src/async.zig`; `kvstore/README.md`
  owns the selected public policy. Acceptance is repeated real-runtime tests
  proving same-capability success, cross-tenant/collection denial, and no
  unauthorized queue or SQLite work.
- `S08`: The implementation queue defines this slice as tenant/collection
  capabilities, quotas, queue-memory limits, and denial tests after S07. The
  plan adds immutable host-issued tenant plus collection identity, a documented
  configurable quota policy, atomic queued-byte reservation/release, and a
  consistent denial matrix for put/get/delete/scan. Acceptance requires
  deterministic pre-admission rejection, no budget overrun, and budget reuse
  after completion, failed post, cancellation, and shutdown.

No split is proposed. Capability identity and quota/queued-memory admission are
one policy boundary: splitting them would leave authorization and resource
accounting untested together. Durable storage metering and protocol policy are
explicitly excluded.

## Commands and results

- `sed -n '1,320p' AGENTS.md`: passed; repository ownership, lifecycle,
  verification, docs, and role constraints were read.
- `sed` of `.agents/skills/dokku/SKILL.md` and `.agents/skills/slicer/SKILL.md`:
  passed; documentation search/check workflow and planning role contract were
  read.
- `sed -n '1,220p' docs/README.md` and `docs/memory/README.md`: passed; docs
  routing and the empty memory index were read.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search` for
  `ADR-002`, `QuickJS`, `S08`, tenant, quota, authorization, and queue terms:
  passed; it located the ADR, implementation queue, and predecessor records.
- `sed` of `docs/adr/0002-sqlite-kvstore.md`, `docs/implementation/SLICES.md`,
  the current slice, and predecessor planning/coding/testing records: passed;
  the decision, sequencing, existing API contract, and prior S07 exclusions
  were checked.
- `rg --files -g 'AGENTS.md' -g 'CLAUDE.md' ...`: passed; only root
  `AGENTS.md` applies to `kvstore/` and this slice.
- `find kvstore ...`, `sed`/`rg` of `kvstore/src/quickjs.zig`,
  `kvstore/src/async.zig`, `kvstore/build.zig`, `kvstore/README.md`, and tests:
  passed; current QuickJS capabilities contain token/collection only, the
  async queue bounds request count but not bytes, and completion cleanup has
  multiple terminal paths that S08 must account for.
- `git branch --show-current; git worktree list; git status --short`: passed;
  branch is `feat/kvstore-isolation`, this is the only worktree, and the only
  pre-existing untracked path is this slice directory.
- `zig version`: passed; printed `0.16.0`.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed before plan edits with `errors: 0`, `issues: []`, `ok: true`, and
  `warnings: 0`.
- `apply_patch` updating the slice plan and creating this handoff: passed; no
  code, tests, README, or unrelated docs were edited.
- Focused S08 tests/build: not run; this role planned only and S08 behavior is
  not implemented yet.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`
  after edits: passed with `errors: 0`, `issues: []`, `ok: true`, and
  `warnings: 0`.

## Findings

- The slice is correctly sized as one policy/admission change over the S07
  QuickJS adapter. The tenant/collection identity, quota checks, queue-byte
  reservations, and denial matrix must agree on one pre-enqueue boundary.
- `Capability` currently stores borrowed token and collection slices and builds
  a collection prefix from only the collection name. S08 must make tenant
  identity explicit and ensure identity remains valid after host inputs are
  released; it must also prevent same-name cross-tenant access.
- `AsyncStore` has a fixed request-count queue and copied request payloads but
  no queued-byte accounting. QuickJS computes scoped keys and encoded values
  before submission, so admission must account for those copied bytes and
  release them on all completion/drop/cancel/close paths.
- `quickjs.zig` currently reports closed/queue/storage failures through JS
  throws and has a host-completion callback. S08 must add a stable documented
  authorization/quota distinction without changing the predecessor's Promise
  and host-thread ownership guarantees.
- The ADR and S08 queue entry do not specify quota dimensions, constants,
  capability token shape, or public error names. The plan makes these
  injectable coding choices explicit and limits them to request and queued
  memory bounds; durable storage quotas require an owner decision and are not
  silently inferred.
- No owner message was received during this session.

## Limitations

- No S08 implementation, tests, README update, or runtime behavior was changed
  or verified by this planning session. The coding role must establish and
  independently test the exact policy and accounting implementation.
- Zig 0.17.0 was not available or verified; only Zig 0.16.0 was observed.
- ADR-002 §10 is a narrative reference rather than a numbered heading. This
  traceability issue matches predecessor slices and is not a reason to split.
- The UI test gate does not apply because no `ui/` paths change.

## Next handoff

The coding role should implement the plan only in `kvstore/src/quickjs.zig`,
the smallest necessary additive part of `kvstore/src/async.zig`, focused tests,
and `kvstore/README.md`. It must first choose/document the capability and quota
API, then prove tenant/collection isolation and consistent authorization
denials before queue admission. Add deterministic tests for quota and queued
memory exhaustion, reservation release on every terminal path, failed post,
cancellation, close, repeated deinit, allocation failure, and concurrent
same/different-tenant access. Preserve the S07 source boundary and lifecycle
guarantees. Run focused QuickJS tests twice, the full package suite, formatting,
diff checks, and `dokku check --format json`; testing should independently
exercise denial and budget-reuse paths, and architecture review should verify
no script-controlled capability widening, no over-budget queue state, and no
double release or worker/runtime ownership regression.
