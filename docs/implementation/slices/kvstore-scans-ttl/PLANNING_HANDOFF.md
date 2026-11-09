RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-09.

## Changed paths

- `docs/implementation/slices/kvstore-scans-ttl/slice.md`
- `docs/implementation/slices/kvstore-scans-ttl/PLANNING_HANDOFF.md`

## Requirement mapping

- `ADR-002 §8`: ADR-002 has no literal numbered §8 heading. I mapped the
  supplied reference to the Decision text requiring binary keys/values,
  expiration and update metadata in a `WITHOUT ROWID` table, read-time expiry
  filtering, and bounded deletion of expired data. The owner is the standalone
  `kvstore/src/root.zig` schema/API, with `kvstore/README.md` as the public
  contract and package tests as behavior evidence. The plan requires schema
  compatibility, deterministic expiry semantics, hidden expired rows, and
  bounded cleanup. Runtime evidence is not available in planning.
- `S05`: The implementation queue defines this slice as bounded binary-prefix
  scans, cursors, expiry filtering, and cleanup after S04. The plan keeps the
  work in the existing synchronous `kvstore/` boundary: scan result ownership,
  lexicographic binary pagination, expiry-aware reads, bounded cleanup, README
  documentation, and focused tests. Acceptance is a repeated isolated package
  test run plus source-boundary and docs checks; no async, host-runtime,
  capability, protocol, or recovery work is included.

## Commands and results

- `sed -n '1,260p' AGENTS.md`: passed; repository layering, SQLite ownership,
  lifecycle, verification, and slice-role rules were read.
- `sed -n '1,240p' .agents/skills/slicer/SKILL.md` and `sed -n '1,240p'
  .agents/skills/dokku/SKILL.md`: passed; slicer role contract and required
  docs-index/search/check workflow were read.
- `sed -n '1,240p' docs/README.md` and `sed -n '1,240p'
  docs/memory/README.md`: passed; documentation routing and the empty memory
  index were read.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search
  'ADR-002 S05 kvstore scan TTL cursor prefix expiry cleanup'`: completed; it
  returned only the implementation queue, so ADR, queue, current slice, and
  package sources were read directly.
- `sed` of `docs/adr/0002-sqlite-kvstore.md`,
  `docs/implementation/SLICES.md`, the current slice, and predecessor
  kvstore slice/handoff files: passed; ADR narrative, sequencing, and prior
  API/acceptance conventions were inspected.
- `rg --files -g 'AGENTS.md' -g 'CLAUDE.md' ...`: passed; only root
  `AGENTS.md` exists, with no nested guidance in `kvstore/` or `docs/`.
- `rg -n -i 'scan|prefix|ttl|expir|cursor|cleanup|S05|§8|expires|kvstore_entries' .`:
  passed; no existing S05 implementation or caller was found. Existing
  `kvstore/src/root.zig` is the sole package implementation/test module and
  `kvstore/build.zig` runs both package smoke and root tests.
- `sed` of `kvstore/src/root.zig`, `kvstore/src/smoke_test.zig`,
  `kvstore/README.md`, and `kvstore/build.zig`: passed; the current schema has
  key/value/version/counter but no expiry, and all current operations are
  synchronous with private SQLite handles.
- `git status --short`, `git branch --show-current`, and `git worktree list`:
  passed; branch is `feat/kvstore-scans-ttl`, the checkout is the only listed
  worktree, and only this new slice directory was untracked before planning.
- `apply_patch` updating the slice plan and creating this handoff: passed; no
  code, tests, README, or unrelated docs were edited.
- `zig version`: not run; predecessor handoffs record Zig 0.16.0, but this
  planning session did not independently execute the compiler.
- `cd kvstore && zig build test`: not run; this role plans only and S05 behavior
  does not yet exist.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  not run after the plan edits; coding/testing/review must run the required
  docs gate before completion.

## Findings

- The slice is correctly sized as one synchronous package boundary. Prefix
  scans, cursors, read-time liveness, and cleanup all share the BLOB key order
  and expiry metadata, while tests can prove the interaction in one module.
- The current `kvstore_entries` table has no expiry or update timestamp. The
  coding role must evolve it without losing S03/S04 rows, counters, versions,
  or binary values, and must preserve the existing allocator/lifecycle API
  contracts.
- No S05 callers or prior scan/TTL API exist. The plan therefore makes the
  implementation choice explicit: a binary-safe continuation cursor, a
  caller-bounded page, deterministic/testable observation time, and bounded
  cleanup. Exact public names remain a coding decision documented in the
  README.
- Expiry filtering must apply consistently to `get`, `exists`, `version`, and
  scans because ADR-002 says expired data is filtered at read time; cleanup is
  separate physical deletion and must never exceed its requested batch.
- No owner message was received during this session.

## Limitations

- No S05 implementation or runtime behavior was changed or verified by this
  planning session. Package tests, repeated focused behavior, source-boundary
  inspection, and the docs gate remain for later roles.
- ADR-002 does not specify exact public method names, cursor encoding, page
  limits, clock source, or expired-row replacement semantics. The plan records
  recommended deterministic semantics and requires the coding role to choose,
  document, and test one coherent contract; this is not a blocker because the
  preceding slices use the same approach for underspecified API details.
- The ADR mentions update timestamps without saying whether they are public.
  The plan keeps them private unless the selected API genuinely needs them.
- The available compiler version was not run in this session; prior slice
  evidence records Zig 0.16.0, while ADR-002 targets Zig 0.17.0. Later roles
  must report the actual compiler and avoid unsupported compatibility claims.
- The UI test gate does not apply because this slice changes no `ui/` paths.

## Next handoff

The coding role should implement the planned standalone `kvstore/` boundary:
schema-compatible expiry metadata, an expiry-aware write API, binary prefix
scan results with owned buffers and strict cursor progress, consistent
read-time filtering, and transactionally bounded cleanup. It should update
`kvstore/README.md`, preserve all existing CRUD/atomic tests, add focused
binary/pagination/TTL/reopen/cleanup/failure tests, choose and document exact
API names and time/cursor semantics, run the package suite repeatedly with the
actual Zig version, inspect forbidden dependencies/public SQLite handles, and
run `dokku check --format json`. The testing role should independently verify
the page-boundary, expiry-at-observation-time, cleanup-limit, migration, and
ownership/resource cases; architecture review should check the private SQLite
boundary and whether concurrent mutation semantics are honestly documented.
