RESULT: pass

## Session

Independent testing role, correction pass 8 of 10, Codex, 2026-11-12,
Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z1-typed-kv-contracts/TESTING_HANDOFF.md` —
  replaced with this independent pass-8 evidence.

No tests were added in this pass: the correction already included the focused
malformed-record regression, and the existing independent KV/index/transaction
tests cover the remaining requirements.

## Requirement mapping

- **ADR-0004 KV practices 1–3; stored value/version format; ADR-0002**:
  The malformed persisted JSON regression in
  `src/app/repository/transaction_test.zig` now asserts the stable public
  `error.InvalidRecord`; the unknown envelope format asserts
  `error.InvalidKvRow`. The focused KV/migration/transaction suite and full
  host CI passed. Existing tests cover typed envelopes, codec-specific schema
  versions, supported migration, identity validation, bounds, reopen, and
  durable revisions.
- **ADR-0004 practices 2/4; invariant 3; FIX-TENANTS**: existing tests cover
  canonical tenant keys, tenant mismatch rejection, colliding logical
  identifiers in separate tenants, tenant-scoped indexes, duplicate indexed
  identities, stale-index fail-closed behavior, and atomic index replacement.
  The focused suite passed.
- **ADR-0004 practices 5–6; invariants 3/4; FIX-DURABLE**: existing tests
  cover insert-only semantics, expected-revision CAS and exact increments,
  rollback, migration rollback, commit-fault rollback, terminal transaction
  lifecycle, outbox transaction coupling, and close/reopen durability. The
  focused suite and full host CI passed.
- **ADR-0004 practices 7–9; invariants 3/4; ADR-0002**: the correction
  preserves distinct `PayloadTooLarge`, `UnsupportedVersion`, and
  `OutOfMemory` mappings while normalizing parser/type failures to
  `InvalidRecord`; bounded reads, cleanup, storage faults, and durable
  recovery remain covered by the existing tests. The docs gate and diff check
  passed.

## Commands and results

- Read `AGENTS.md`, slicer and dokku guidance, docs indexes, the slice plan,
  all prior handoffs/gates, ADR-0002, and `pigeon-lns-zig-rewrite/ADR-001-zig.md`:
  passed.
- `git diff 36170e87ca2a77a3a357c0d95bfa343323682126`: inspected the complete
  correction diff and current tree.
- `make tagline-host-test TAGLINE_TEST_FILTER='typed KV transaction rejects malformed'`:
  passed, exit 0.
- `make tagline-host-test TAGLINE_TEST_FILTER='kv|migration|transaction'`:
  passed, exit 0.
- `make tagline-host-ci`: passed, exit 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check 36170e87ca2a77a3a357c0d95bfa343323682126`: passed, exit 0.

## Findings

- The architecture review's blocking finding is resolved: malformed JSON,
  parser/type failures, and fixture migration decode failures are exposed as
  the stable application-level `InvalidRecord` error instead of Zig JSON
  parser error names.
- `PayloadTooLarge`, `UnsupportedVersion`, and `OutOfMemory` remain distinct
  through the codec boundary, as verified by the focused and full suites.
- No production code was changed by this testing role.

## Limitations

- No OS-level busy/locked or disk-full condition was induced; deterministic
  fault-hook coverage remains the available substitute.
- No allocator-fault injection was added; existing full Debug coverage and
  commit-fault cleanup tests provide the observed lifecycle evidence.
- Outbox claim/lease/retry/dead-letter/retention remains excluded for the
  sibling transactional-outbox slice.
- No UI gate applies because no `ui/` path changed.

## Next handoff

Architecture review should independently confirm the stable malformed-record
error mapping, preservation of the distinct size/version/allocation errors,
and that the prior generic-codec, transaction-lifecycle, tenant/index, CAS,
rollback, and durability behavior remains intact. The testing evidence for
pass 8 is complete.
