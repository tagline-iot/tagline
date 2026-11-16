RESULT: changes_requested

## Session

Planning role, pass 1 of 10, Codex, 2026-11-16, Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z2-protocol-crypto-parity/slice.md`
- `docs/implementation/slices/z2-protocol-crypto-parity/PLANNING_HANDOFF.md`

## Requirement mapping

- `ADR-0004 §Z2`: The requested objective covers binary/EUI/frame/join codecs,
  crypto, counters, EU868/RX1, MAC, and ADR. The current Zig tree has no
  protocol package, so the plan maps the work to three new pure sub-slices and
  requires fixture-backed acceptance rather than compilation alone.
- `ADR-0004 invariants 1,2`: The plan assigns verification-before-mutation and
  rejected-counter immutability to the crypto/counter boundaries. Durable
  session/repository mutation is explicitly deferred to Z3/Z4/Z5.
- `ADR-0004 invariant 6`: The plan follows `pigeon-lns-lua/AGENTS.md` and the
  native ABI: keys are caller-owned, never logged or serialized into generic
  output, and MIC checks use constant-time equality.
- `ADR-0004 invariant 7`: The plan uses the Lua parity fixture contract and
  native ABI wire-order comments to require stable bytes, explicit widths,
  typed errors, and no unapproved protocol expansion.
- `LUA-CODEC`: Mapped to `pigeon-lns-lua/lib/lorawan/binary.lua`,
  `eui_validator.lua`, `frame.lua`, and `join.lua`, with their focused unit
  tests. The planned Zig owner is `src/lib/lorawan/{binary,eui,frame,join}.zig`.
- `LUA-CRYPTO`: Mapped to `pigeon-lns-lua/lib/lorawan/crypto.lua`, the native
  header/implementation, and Lua/native known-answer tests. The planned Zig
  owner is a provider-independent `src/lib/lorawan/crypto.zig` boundary.
- `LUA-COUNTERS`: Mapped to `frame_counter.lua`, session counter policy, and
  the frame-counter/session tests. The planned owner is a pure
  `src/lib/lorawan/counter.zig` module with no repository dependency.
- `LUA-EU868`: Mapped to `eu868.lua`, `rx1_policy.lua`, power/tx policy, and
  EU868/RX1/airtime tests. The planned owners are `src/lib/lorawan/eu868.zig`
  and `rx1.zig`, with MAC/ADR in the same policy sub-slice.
- `FIX-BYTES`: Mapped to the Z0 ledger BYTES rows, the Lua parity fixture
  contract, and the existing binary/EUI/frame/join/native tests. The plan
  preserves the existing frame/Semtech/native ledger gaps instead of claiming
  them covered implicitly.
- `FIX-COUNTERS`: Mapped to Z0 COUNTERS-001..005 and the Lua counter fixtures;
  acceptance compares result/error and before/after state, including rejected
  cases.
- `FIX-CRYPTO`: Mapped to the Z0 native/frame gaps, native ABI, Lua FFI tests,
  and protocol vectors. Acceptance includes independent known answers,
  constant-time verification, malformed sizes, and secret-redaction review.

## Commands and results

- `sed -n '1,240p' AGENTS.md`: read the repository implementation, ownership,
  protocol boundary, and verification rules.
- `sed -n '1,260p' /Users/viktornareiko/Code/side/tagline/.agents/skills/dokku/SKILL.md`:
  read the project documentation workflow and required docs gate.
- `sed -n '1,280p' /Users/viktornareiko/Code/side/tagline/.agents/skills/slicer/SKILL.md`:
  read the slice role contract and split/hand-off rules.
- `sed -n '1,240p' docs/README.md` and `sed -n '1,240p' docs/memory/README.md`:
  read both required documentation indexes; the memory index has no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-0004 Z2 LUA-CODEC LUA-CRYPTO LUA-COUNTERS LUA-EU868 FIX-BYTES FIX-COUNTERS FIX-CRYPTO'`:
  found the adoption queue, ADR, and earlier Z0/Z1 planning evidence.
- `git status --short`: observed only the pre-existing untracked
  `docs/implementation/slices/z2-protocol-crypto-parity/` slice directory
  before writing the permitted plan and handoff.
- `rg --files ...` and source inspection: confirmed `pigeon-lns-lua/` is the
  authoritative implementation at revision recorded by Z0, while current Zig
  has no `src/lib/lorawan` package.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}` after the
  permitted plan and handoff edits.
- No build, Lua suite, or Zig test was run: planning role is not authorized to
  implement or test the change, and no behavior was changed.

## Findings

- The umbrella is too large for one reviewable slice. It introduces multiple
  new modules and combines independent correctness/security surfaces: codecs
  and crypto, counters, and EU868/RX1 plus MAC/ADR policy.
- The authoritative Lua profile is release 0.1, LoRaWAN 1.0.4, EU868, Class A.
  The native header includes broader 1.1 APIs, but that does not authorize
  claiming 1.1 parity in this slice.
- Z0 already freezes Lua revision `16393b43b014ee6d48e0d7284a2ab56bae0c3893`
  and provides `pigeon-lns-lua/parity/z0/fixtures.json`; Z2 must extend or
  version the fixture corpus for protocol vectors.
- Existing Z0 ledger gaps explicitly include frame, Semtech, and native ABI
  byte vectors. The plan keeps Semtech transport out of scope and requires
  the coding role to resolve only the protocol gaps owned by its selected
  sub-slice.
- The plan includes a documentation update for the new public protocol
  boundary and requires the dokku check; no new architecture decision is
  needed unless the crypto provider or supported protocol profile changes.

## Limitations

- The separate remote Zig project mentioned by the source ADR is unavailable
  in this checkout; planning is based on the current repository and the
  authoritative Lua checkout.
- Exact Zig crypto/provider integration and OpenSSL target availability must be
  resolved by the coding role within `z2-codec-crypto`; the plan deliberately
  does not prescribe a native implementation.
- The owner must approve the three proposed slice IDs before implementation
  proceeds. Until then, the umbrella slice remains `changes_requested` and no
  coding handoff should start.

## Next handoff

The slice owner should approve the proposed split in this order:

1. `z2-codec-crypto` — codecs, join values, crypto, and FIX-BYTES/FIX-CRYPTO.
2. `z2-counters` — pure counter reconstruction and rejection semantics.
3. `z2-eu868-mac-adr` — EU868/RX1, MAC commands, and ADR policy.

After approval, create or revise the corresponding slice plans with the same
requirement mappings, then have each coding role add only its pure Zig modules,
fixture consumer/vector tests, and the protocol documentation it owns. Each
sub-slice must run its focused host test command, the Lua/Zig fixture
comparison, and `dokku check --format json`; it must not add transport,
database, actor, tenant, or application event dependencies.
