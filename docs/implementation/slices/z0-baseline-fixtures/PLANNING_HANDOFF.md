RESULT: pass

## Session

Planning role, pass 1 of 10, Codex, 2026-11-12, Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z0-baseline-fixtures/slice.md`
- `docs/implementation/slices/z0-baseline-fixtures/PLANNING_HANDOFF.md`

## Requirement mapping

- `ADR-0004 §Z0`: Plan requires a frozen Lua revision, a source/test/migration/API inventory, neutral fixtures, deterministic Lua execution, a Zig-foundation capability report, and a complete ledger before Z1. Evidence checked: `docs/adr/0004-pigeon-lns-zig-rewrite.md`, `pigeon-lns-zig-rewrite/ADR-001-zig.md`, and the Z0 ticket.
- `ADR-0004 invariants 3/4/7`: Plan maps tenant scoping to Lua tenancy seams, durable authority/restart to transition/outbox/recovery seams, and compatibility to byte/message/API/persisted fixtures. Evidence checked: ADR-0004, ADR-001 invariants, Lua parity contract, and current actor/outbox/storage modules.
- `LUA-BASELINE`: Plan identifies `pigeon-lns-lua/AGENTS.md`, its docs authority, exact current commit `16393b43b014ee6d48e0d7284a2ab56bae0c3893`, source directories, migrations, OpenAPI, native ABI, and focused tests. Final export must re-capture the revision.
- `FIX-BYTES`: Plan covers binary/EUI/frame/Semtech values, canonical lowercase hex and explicit widths, malformed cases, and deterministic Lua output.
- `FIX-COUNTERS`: Plan covers reconstruction, rollover, replay, gap, exhaustion, downlink allocation, fixed clocks, and no mutation on rejection.
- `FIX-TENANTS`: Plan covers tenant identity normalization, gateway/session selection, colliding DevAddr, disabled/ambiguous candidates, and cross-tenant isolation.
- `FIX-DURABLE`: Plan covers transaction effects, rollback, restart reload, idempotent retries, actor message identity, and outbox delivery effects.

## Commands and results

- `git status --short --branch`: observed `## feat/z0-baseline-fixtures`; the slice directory was the only untracked work.
- `git worktree list`: observed this checkout only, at `/Users/viktornareiko/Code/side/tagline`.
- `git rev-parse HEAD`: `646488e4cc8b0bcb499c920b114c6ed6bcf07355`.
- `git -C pigeon-lns-lua rev-parse HEAD`: `16393b43b014ee6d48e0d7284a2ab56bae0c3893`.
- `rg --files pigeon-lns-lua ...`: observed 285 Lua/C/SQL/YAML source, migration, and test files; no existing neutral Z0 corpus or ledger.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'Pigeon baseline fixture parity ledger Lua Zig'`: returned only the planning queue, so the plan relied on the authoritative ADR, ticket, Lua parity document, and source files.
- `zig version`: no usable output was available in this session; compiler evidence is explicitly a coding-role limitation.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- No build, Lua test, or fixture runner was run because this role may plan only and the runner does not yet exist.

## Findings

- The Lua source is in the current repository under `pigeon-lns-lua/`, not a sibling checkout. Its own `AGENTS.md` makes code, migrations, and executable tests authoritative and identifies the current 1.0.4/EU868/Class A/OTAA profile.
- `pigeon-lns-lua/docs/rewrite/PARITY.md` already defines the neutral fixture contract: fixture ID, source revision, requirement IDs, lowercase wire hex, explicit widths, input state, clocks, expected result/error, and durable/output effects. The plan adopts that contract and requires splitting its starting rows into evidence-backed rows.
- Existing fixtures are limited to management identifier cases and a TS014 EU868 JSON profile; the requested byte, counter, tenant, actor, and durable corpus must therefore be created.
- The current Zig workspace has relevant local foundations (`src/lib/actor/actor.zig`, KV/outbox/tenant repositories, SQLite DB layer and tests), but its current code cannot be accepted as the separate remote foundation without exact revision/toolchain/capability evidence.
- The proposed work is one bounded discovery/export slice. It does not warrant a split at planning time unless remote inspection or fixture generation turns into implementation of protocol/storage behavior.

## Limitations

- The separate remote Zig project referenced by ADR-001 was not available as a distinct checkout in this session; record that fact and any owner/blocker in the ledger rather than claiming inspection.
- No owner identity for the future ledger rows is encoded in the repository. The coding role must populate the named owner field from the slice owner/maintainer, or leave the row explicitly unresolved and report it.
- The exact compiler, dependency lock, and target profile are not observable because `zig version` was unavailable in this session.

## Next handoff

The coding role should implement only the plan's evidence package: freeze and verify the Lua revision, create `DISCOVERY.md`, `PARITY_LEDGER.md`, a versioned canonical neutral fixture corpus, and a Lua exporter/runner. It must inventory every row from the Lua code/migrations/tests, run focused Lua tests and the runner twice, assess local versus remote Zig foundations, record owners/deviations/gaps, and run the docs check. It must not implement Pigeon traffic or alter Lua behavior. If remote access or toolchain evidence is unavailable, preserve that as an explicit limitation/blocker in the ledger and handoff.
