RESULT: changes_requested

## Session
Planning role, pass 1 (re-run after owner change request), Claude Sonnet 5.5, 2026-11-13. Used `.agents/skills/dokku/SKILL.md` for docs commands.

## Changed paths
- docs/implementation/slices/z1-runtime-storage-contracts/slice.md (added one Remaining-limitations bullet; `## Proposed slices` kept as is)
- docs/implementation/slices/z1-runtime-storage-contracts/PLANNING_HANDOFF.md

## Requirement mapping
The slice plan's requirement map is complete and unchanged. The objective spans three independent subsystems, so it is split instead of planned as one:
- ADR-0004 §Z1 / invariants 3-4 / LUA-ACTOR / FIX-TENANTS -> `z1-runtime-actor-shell` (already exists, commit 36170e8, ready_for_owner_review).
- ADR-0004 KV practices 1-9 / ADR-0002 / FIX-DURABLE -> `z1-typed-kv-contracts` (already exists, commit f62d0b1, ready_for_owner_review).
- ADR-0003 / LUA-OUTBOX -> `z1-transactional-outbox` (not yet present under docs/implementation/slices; remaining work). Existing foundation to build on: src/app/outbox/{relay,transport}.zig, src/app/repository/impl/outbox_repository.zig and its tests.
Evidence: directory listing and slice.md State fields of the two sibling slices, `git log`. I did not run the Zig tests.

## Commands and results
- `ls docs/implementation/slices/*`, `grep` of sibling slice.md State: both siblings `Status: ready_for_owner_review`, `Last workflow result: pass`.
- `ls src/app/outbox src/app/repository/impl`: outbox relay/repository files exist.
- `dokku check --format json`: `{"errors":0,"ok":true,"warnings":0}` (before my slice.md edit; the edit is plain text).

## Findings
- The umbrella slice is too large and its requirements are independent; the split already proposed in slice.md is correct and two of three parts are already built.
- Z0 parity ledger exists at docs/implementation/slices/z0-baseline-fixtures/PARITY_LEDGER.md, so the slice.md note that fixtures are "not present" may be stale; the next planner of the outbox slice should check it.
- No owner message received.

## Limitations
- Did not read ADR-001-zig.md or run builds; split decision rests on structure and sibling status.
- Pre-existing uncommitted change to slice.md State (slicer's own) was left alone.

## Next handoff
Owner: approve the split, close this umbrella slice, and queue `z1-transactional-outbox` (plan it against ADR-0003, `pigeon-lns-zig-rewrite/ADR-001-zig.md` §Z1/practices 4-9, and the existing relay code). No coding on this umbrella slice.
