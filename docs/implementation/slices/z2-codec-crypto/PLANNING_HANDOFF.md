RESULT: pass

## Session

Planning role, pass 1 of 10, Codex, 2026-11-16, Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z2-codec-crypto/slice.md`
- `docs/implementation/slices/z2-codec-crypto/PLANNING_HANDOFF.md`

## Requirement mapping

- `ADR-0004 §Z2`: The slice is the approved first Z2 sub-slice: pure binary/EUI/frame/join representation plus provider-independent crypto. The owning boundary is a new `src/lib/lorawan/` package, with test-root registration and a versioned Lua parity corpus under `pigeon-lns-lua/parity/z2/`. The coding role must prove focused Zig tests, Lua/Zig fixture equality, and the package's absence of DB, actor, transport, HTTP, and application-policy dependencies. Evidence inspected: `docs/adr/0004-pigeon-lns-zig-rewrite.md`, `pigeon-lns-zig-rewrite/ADR-001-zig.md`, the Z2 ticket, the current `build.zig`/`src/test_root.zig`, and the current tree, which has no Lorawan Zig package.
- `ADR-0004 invariants 1,2`: This pure slice cannot perform durable mutation, but its crypto verification and decode APIs must return an authenticated/usable result only after validation and must leave caller state/buffers unchanged on rejection. The codec/crypto tests cover malformed data, bad MIC, invalid lengths, and failed-provider paths; durable verify-before-persist and counter persistence remain Z3–Z5 responsibilities. Evidence inspected: ADR-0004 invariants, `pigeon-lns-lua/docs/lorawan/implementation/areas/frame-codec.md`, `areas/crypto.md`, and Lua `crypto.lua`/`frame.lua`.
- `ADR-0004 invariant 6`: Keys remain caller-owned and are not retained, logged, serialized, or exposed through generic errors/events. `src/lib/lorawan/crypto.zig` provides the public boundary, while any backend is private. Constant-time MIC equality is a source/API review obligation backed by equal and first-/last-byte mismatch tests; ordinary early-exit comparison is prohibited. Evidence inspected: `pigeon-lns-lua/AGENTS.md`, ADR-001 invariant 6, the native `pigeon_lorawan.h` contract, and Lua crypto tests.
- `ADR-0004 invariant 7`: Wire representations, explicit widths, endian rules, typed failures, and fixture schema must remain stable. `binary.zig`, `eui.zig`, `frame.zig`, `join.zig`, and `crypto.zig` are covered by canonical lowercase-hex fixtures with repeated Lua export. Evidence inspected: ADR-0004 invariant 7, `pigeon-lns-lua/docs/rewrite/PARITY.md`, `pigeon-lns-lua/docs/SPEC.md`, and the Z0 `PARITY_LEDGER.md`/`DISCOVERY.md`.
- `LUA-CODEC`: Port the behavior of `lib/lorawan/{binary,eui_validator,frame,join}.lua`: u8/u16/u24/u32 LE primitives, bitfields/MHDR/FCtrl, EUI/DevAddr reversal, data-frame parsing/building, join request/accept bodies, CFList, and typed malformed-input behavior. Planned Zig owners: `src/lib/lorawan/{binary,eui,frame,join}.zig`; oracle tests: `lorawan_binary_test.lua`, `eui_value_test.lua`, `lorawan_frame_codec_test.lua`, and `lorawan_join_codec_test.lua`.
- `LUA-CRYPTO`: Port the release-profile behavior of `lib/lorawan/crypto.lua` and its native `pgl_*` oracle: AES-128/CMAC, 1.0.x session-key derivation, Join-Request/data MIC generation and verification, FRMPayload crypt, and 1.0.x Join-Accept seal/open. Planned Zig owner: `src/lib/lorawan/crypto.zig`, with a provider-independent public API. Oracle evidence: `lorawan_crypto_service_test.lua`, `native_lorawan_ffi_test.lua`, `join_crypto_port_test.lua`, `uplink_crypto_port_test.lua`, and `downlink_crypto_port_test.lua`.
- `FIX-BYTES`: Extend the Z0 fixture contract for codec-owned byte vectors and preserve its explicit frame/native gaps and Semtech exclusion. The Lua runner must emit deterministic canonical JSON twice; Zig tests consume the same vectors and compare exact bytes/error categories. Evidence inspected: Z0 `PARITY_LEDGER.md`, `DISCOVERY.md`, `pigeon-lns-lua/parity/z0/fixtures.json`, and the parity contract.
- `FIX-CRYPTO`: Add synthetic, non-secret known answers for AES/CMAC, key derivation, join/data MIC, payload encryption, Join-Accept, malformed sizes, bad verification, and redaction. Compare Lua/native oracle results to Zig byte-for-byte and review the implementation for constant-time equality and no secret diagnostics. Evidence inspected: Lua crypto area requirements, native header, Lua FFI tests, RFC 4493/LoRaWAN references named by the Lua docs, and Z0 fixture conventions.

The slice is the right size for one review: codec and crypto share the same stateless wire/API and fixture boundary, while counters and regional/MAC policy have independent state/policy requirements and are already separate dependent slices (`z2-counters`, `z2-eu868-mac-adr`). No split is proposed.

## Commands and results

- `sed -n '1,260p' AGENTS.md`: read the repository implementation boundaries, ownership rules, and host verification commands.
- `sed -n '1,260p' .agents/skills/dokku/SKILL.md`: read the required docs search, write-back, and `dokku check` workflow.
- `sed -n '1,280p' .agents/skills/slicer/SKILL.md`: read the slice planning contract, scope restrictions, handoff format, and gate rules.
- `sed -n '1,220p' docs/README.md` and `sed -n '1,220p' docs/memory/README.md`: read both required documentation indexes; the memory index has no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-0004 Z2 LUA-CODEC LUA-CRYPTO FIX-BYTES FIX-CRYPTO'`: found the Z2 queue/plan and no separate requirement document for these aliases.
- `git status --short --branch`: observed `## feat/z2-codec-crypto` and only the pre-existing untracked slice directory before planning edits.
- `git worktree list`: observed the current checkout only at `/Users/viktornareiko/Code/side/tagline`.
- `rg --files src`: confirmed there is no existing `src/lib/lorawan` package; current protocol behavior is not implemented in Zig.
- `git -C pigeon-lns-lua rev-parse HEAD`: observed the Z0-frozen Lua revision `16393b43b014ee6d48e0d7284a2ab56bae0c3893`.
- `git -C pigeon-lns-lua status --short --branch`: observed the nested Lua checkout is already dirty from Z0 fixture work (`parity/`, `scripts/z0-fixtures.lua`, and a fixture test); these changes were not edited by this planning role.
- `sed`/`rg` over the Lua codec/crypto modules, focused tests, native header, protocol docs, Z0 ledger, and Z0 discovery: observed the source seams and contracts recorded above.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed with `{"errors":0,"issues":[],"ok":true,"warnings":0` after the permitted plan and handoff edits. The next role must rerun it after coding/docs changes; planning did not run build or behavior tests.

## Findings

- The prior umbrella planning session correctly split Z2 into three reviewable slices. This slice is the codec/crypto portion and should not absorb counter reconstruction or EU868/MAC/ADR behavior.
- The authoritative implementation is the nested Lua/C project at the Z0-frozen revision, not the current Zig app. Lua's profile is LoRaWAN 1.0.4, EU868, Class A, OTAA; the native header's broader 1.1 API is not permission to implement 1.1 or rejoin here.
- Z0 already defines the neutral fixture schema and has only basic bytes/EUI vectors. Frame and native byte vectors were explicit Z0 gaps; this slice must add only its owned codec/crypto vectors and must not claim Semtech transport coverage.
- The current Zig build uses a monolithic `src/test_root.zig` and has no protocol module. The coding role should add focused modules/tests and register them through the existing test root without importing application layers.
- The public crypto API must be provider-independent. Selecting Zig standard crypto, a private native adapter, or another backend is a coding decision, but backend/provider types must not leak into callers or weaken key ownership and constant-time requirements.
- No new ADR is needed for the planned implementation. A new decision is needed only if coding discovers that the frozen 1.0.4 profile, key boundary, or provider-independent API cannot be met.

## Limitations

- The separate remote Zig project referenced by ADR-0004 is unavailable in this checkout; local Zig foundations are not evidence of that project's protocol or target capabilities.
- Planning did not execute Zig, Lua, native, sanitizer, or parity tests. The commands in `slice.md` are acceptance gates for coding/testing roles.
- The nested Lua checkout has pre-existing uncommitted Z0 fixture changes. They are treated as the parity authority/evidence and were not modified in this role; coding must preserve the frozen revision metadata and report any fixture-runner/toolchain issue.
- Constant-time behavior cannot be established by timing tests alone. The testing role should combine mismatch vectors with implementation/source review and explicitly report the primitive used.
- Restart, durable state, root-key OS isolation, counter persistence, and application side effects are outside this pure slice and remain later Z1/Z3/Z4/Z5 gates.

## Next handoff

The coding role should implement only the plan's pure protocol boundary and owned fixture evidence:

1. Add `src/lib/lorawan/{binary,eui,frame,join,crypto}.zig` (or an equivalently cohesive pure package), with typed fail-closed errors, explicit LE/wire-order behavior, owned/borrowed buffer contracts, and a provider-independent crypto surface.
2. Add focused Zig tests and register them in `src/test_root.zig`; cover success, malformed/truncated, invalid-size/capacity, bad-MIC, no-mutation, ownership, and constant-time review cases.
3. Extend the neutral Z2 fixture corpus/runner from the Z0 contract with synthetic byte and crypto vectors, preserving frozen Lua revision, lowercase hex, explicit widths, and null/absent distinctions. Do not modify Lua behavior or claim unresolved Semtech/native gaps.
4. Add/update the narrow protocol reference or architecture documentation required for the new public boundary, then run the focused Zig test command, the Lua runner twice with canonical-output comparison, `make tagline-host-ci`, and `dokku check --format json`.
5. Report the exact crypto backend/provider, constant-time primitive, changed paths, fixture IDs, and any unavailable oracle/toolchain evidence so testing and architecture review can independently verify the boundary.
