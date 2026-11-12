RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-12,
Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/kvstore-explicit-operation-names/slice.md`
- `docs/implementation/slices/kvstore-explicit-operation-names/PLANNING_HANDOFF.md`

Only the slice plan and this handoff were changed. No production code, tests,
or unrelated documentation were edited.

## Requirement mapping

- **RAW-OPS-001 — explicit raw names**: The plan maps the user request to the
  public synchronous core and transaction APIs, all package raw callers, and
  the existing `kvstore/README.md` reference. Tests must compile and exercise
  `putRaw/getRaw/deleteRaw/insertRaw`; the focused package build is the gate.
- **RAW-OPS-002 — upsert semantics**: Existing `putInTransaction` is the
  authoritative implementation seam for replacement, expiry, and versioning.
  The plan requires `putRaw` to preserve that behavior and tests create,
  replace, copy inputs, advance version once, commit, and reopen.
- **RAW-OPS-003 — create-only semantics**: Existing raw table constraints and
  stable SQLite error mapping define duplicate behavior. The plan requires
  `insertRaw` to reject duplicates without changing stored bytes/version and
  covers owned/missing reads and boolean deletion, including transaction error
  cleanup.
- **RAW-OPS-004 — structured API preservation**: ADR-001's typed repository
  practices and the current `RecordInput`/`Record` implementation remain
  authoritative. The plan excludes renaming or routing structured record APIs
  through raw methods and gates with the focused host KV/migration/transaction
  suite plus full host CI.

## Commands and results

- `sed -n '1,260p' AGENTS.md`: passed; read repository layering, ownership, and
  verification guidance.
- `sed -n '1,240p' .agents/skills/dokku/SKILL.md`: passed; read docs routing,
  search, and docs-gate rules.
- `sed -n '1,240p' docs/README.md; sed -n '1,240p' docs/memory/README.md`:
  passed; read the docs and memory indexes first; memory index has no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search kvstore`:
  passed; located ADR-002, the implementation queue, and package references.
- `sed`/`rg` reads of the current slice plan, `kvstore/README.md`,
  `kvstore/src/root.zig`, `kvstore/src/root_test.zig`, `kvstore/src/async.zig`,
  `kvstore/src/benchmark.zig`, `kvstore/src/recovery_test.zig`,
  `src/app/repository/impl/kv_repository.zig`,
  `src/app/repository/transaction.zig`, the Z1 ticket, and
  `pigeon-lns-zig-rewrite/ADR-001-zig.md`: passed; current raw and structured
  APIs/callers and authoritative typed-storage semantics were inspected.
- `git status --short; git log -8 --oneline --decorate`: passed; observed the
  requested feature branch with pre-existing implementation changes and the
  untracked slice directories; no branch/worktree changes were made.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  not run before edits in this role; it is listed as a later acceptance gate.

## Findings

- This is the right size for one slice: a small public API naming/semantic
  clarification in one core package, with mechanical caller updates and
  focused tests. It does not need a split.
- The current raw core methods are `Store.put/get/delete` and
  `Transaction.put/delete`; the current create-only structured method is
  `insertRecord`, while typed application repositories already use structured
  operations. The plan therefore distinguishes raw and structured names rather
  than changing typed repository policy.
- `putRaw` can preserve the existing upsert implementation and version/expiry
  behavior. `insertRaw` should use a plain insert and the package's existing
  stable constraint mapping; no new error taxonomy is needed.
- The async worker currently dispatches raw core `put/get/delete` internally,
  and benchmark/recovery/root tests contain direct raw calls. The coding role
  must update those call sites and verify no ambiguous raw core calls remain.

## Limitations

- The owner request names the new operations but does not explicitly state
  whether deprecated raw aliases must remain. The plan recommends removing
  ambiguous raw aliases unless an observed external package target requires
  compatibility; any retained aliases must be explicitly deprecated and not
  affect structured APIs.
- This planning role did not run Zig or host tests, as implementation and
  validation belong to later roles. No UI gate applies because no `ui/` path is
  in scope.
- Existing unrelated worktree changes were preserved and not edited.

## Next handoff

The coding role should implement only the plan: add explicit raw Store and
transaction names, add/adjust create-only and upsert tests, update internal
async/benchmark/recovery callers and the package README, preserve structured
record APIs, then run the focused package test, focused host regression, full
host CI, and dokku docs check. It should resolve the alias question from
actual callers/tree evidence and record the choice in its handoff.
