# Freeze references and neutral parity corpus

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** A reviewable Pigeon rewrite baseline that identifies the authoritative Lua behavior, freezes its exact revision, inventories supported protocols, migrations, endpoints, invariants, and tests, exports language-neutral fixtures, and records the separate Zig project's exact revision and capabilities.

**Blocked by:** None (can start immediately)

## Acceptance criteria

- [ ] The parity ledger names the frozen Lua revision, Zig/compiler/dependency revisions, target profile, owners, and known disagreements with normative LoRaWAN requirements.
- [ ] Neutral fixtures cover binary and EUI values, counters, errors, clocks, tenant collisions, actor messages, durable state transitions, outbox effects, and representative API responses.
- [ ] Every inventoried behavior row has an authoritative Lua seam, requirement reference, fixture ID or an explicit fixture gap, and an owner.
- [ ] The fixture runner executes successfully against Lua and produces deterministic results.
- [ ] The remote Zig foundation is assessed for actor ownership, bounded admission, restart/recovery, SQLite transactions, KV semantics, outbox semantics, limits, and target builds; unsupported capabilities are recorded as deviations or blockers.
- [ ] No Zig implementation slice is considered started until the discovery report and parity ledger are complete.

## Out of scope

Implementing Pigeon traffic handling, changing Lua behavior, porting protocol code, or resolving every discovered disagreement.
