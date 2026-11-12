# Pigeon LNS Zig rewrite adoption: the interview

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

## Goal

Adopt the Pigeon LNS Zig rewrite ADR in this project and produce an ordered, requirement-traced implementation slice queue from Z0 through Z8.

## Resources

- pigeon-lns-zig-rewrite/ADR-001-zig.md

## Round 1

Settled so far: ADR-001 proposes a Zig rewrite governed by Lua parity, SQLite-backed typed KV persistence, bounded actors, durable outbox semantics, tenant isolation, and operational qualification. It defines nine dependency-ordered slices, Z0 through Z8, with explicit acceptance gates; the existing project already has KV/outbox implementation slices that may provide reusable evidence or foundations.

- **Adopt ADR** Should ADR-001 become the normative direction for the Pigeon LNS rewrite, superseding the prior Elixir direction while preserving compatible decisions already captured in ADR-002 and ADR-003?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Exact queue** Should the deliverable contain exactly nine top-level slices, Z0 through Z8, with no implementation slice before Z0?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Z0 discovery gate** Should Z0 be mandatory before implementation, including freezing the Lua reference revision, exporting neutral fixtures, inventorying requirements, and reconciling the separate Zig project's exact revision and capabilities?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Strict ordering** Should the queue enforce the ADR's dependency order Z0 → Z1 → Z2 → Z3 → Z4 → Z5 → Z6 → Z7 → Z8, while allowing a slice to contain internally reviewable sub-slices without changing that top-level order?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Existing foundations** Should the existing KV-store and transactional-outbox work be treated as evidence or implementation material folded into Z1, rather than as parallel top-level Pigeon slices?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Requirement tracing** Should every queue entry trace its scope and acceptance gate to ADR sections, invariants, Lua source seams, neutral fixture IDs, and explicit known deviations?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Parity evidence** Should a slice be considered complete only when its ADR-specific gate has executable evidence, with compilation or passing Lua tests alone explicitly insufficient for Zig parity?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
- **Queue location** Should the ordered queue be recorded in docs/implementation/SLICES.md, with one detailed document per Z slice under docs/implementation/slices/ and the existing documentation checks remaining required?
  Recommended: Yes.
  Answer: accepted the recommendation (Yes.)
