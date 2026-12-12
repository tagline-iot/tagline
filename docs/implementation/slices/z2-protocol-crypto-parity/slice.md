# Implementation slice: z2-protocol-crypto-parity

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Objective](#objective)
- [Requirement IDs](#requirement-ids)
- [Scope and source of truth](#scope-and-source-of-truth)
- [Scope](#scope)
- [Acceptance gates](#acceptance-gates)
- [State](#state)
- [Handoffs](#handoffs)
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Remaining limitations](#remaining-limitations)
- [Proposed slices](#proposed-slices)

</details>
<!-- docs-nav:end -->

## Objective

Port pure protocol and cryptographic behavior from the authoritative Lua implementation into a standalone Zig layer with fixture-verified codecs, counters, crypto, EU868/RX1 policy, MAC commands, and ADR behavior.

## Requirement IDs

ADR-0004 §Z2,ADR-0004 invariants 1,2,6,7,LUA-CODEC,LUA-CRYPTO,LUA-COUNTERS,LUA-EU868,FIX-BYTES,FIX-COUNTERS,FIX-CRYPTO

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| `ADR-0004 §Z2` | [`docs/adr/0004-pigeon-lns-zig-rewrite.md`](../../../adr/0004-pigeon-lns-zig-rewrite.md); source ADR Z2 row in [`pigeon-lns-zig-rewrite/ADR-001-zig.md`](../../../../pigeon-lns-zig-rewrite/ADR-001-zig.md); Z2 ticket | New pure protocol package under `src/lib/lorawan/`, exports registered from `src/test_root.zig`, plus neutral fixtures under `pigeon-lns-lua/parity/z2/` or a Zig fixture adapter | Per-subarea Zig unit tests and Lua/Zig fixture comparison tests | All selected sub-slice gates pass; package imports no DB, actor, transport, HTTP, or application-policy module, and the fixture ledger records every covered vector and deviation |
| `ADR-0004 invariants 1,2` | Source ADR invariants 1–2: verify MIC/ownership before mutation and never advance counters/nonces for rejected input; Lua `secure-uplink` and `security-state` requirements | Pure counter classifier/reconstructor and crypto verification interfaces; no repository or session persistence | Bad MIC, replay, gap, invalid-width, exhaustion, and rejected-input state-delta fixtures | Rejected inputs return typed errors and leave the supplied state unchanged; accepted values are only exposed after successful verification/classification |
| `ADR-0004 invariant 6` | Source ADR invariant 6 and Lua root-key/native-boundary rules in `pigeon-lns-lua/AGENTS.md`, native ABI header, and crypto tests | Crypto API and tests; key material remains caller-owned and is not formatted into errors/logs/events | Secret-redaction and API-shape review tests; constant-time MIC comparison test using the native/constant-time primitive | Review confirms no root-key serialization or diagnostic path and verification uses constant-time equality |
| `ADR-0004 invariant 7` | Source ADR invariant 7; Lua parity fixture contract in `pigeon-lns-lua/docs/rewrite/PARITY.md`; native ABI wire-order comments | Stable wire codecs, typed errors, explicit widths, and fixture schema | Canonical byte-for-byte vectors plus malformed and unsupported-version cases | Lua and Zig canonical fixture results match, including exact endian representation and stable error category |
| `LUA-CODEC` | Lua `lib/lorawan/{binary,eui_validator,frame,join}.lua`; tests `lorawan_binary_test.lua`, `eui_value_test.lua`, `lorawan_frame_codec_test.lua`, `lorawan_join_codec_test.lua` | New `src/lib/lorawan/{binary,eui,frame,join}.zig`; no caller integration in this slice | u8/u16/u24/u32 LE, bitfields/MHDR/FCtrl, EUI/DevAddr reversal, data-frame and join request/accept/CFList round trips, truncation, invalid lengths, FPort 0/FOpts conflict | Every success and failure vector matches Lua and produces owned output with no partial result on error |
| `LUA-CRYPTO` | Lua `lib/lorawan/crypto.lua`; native ABI `native/libpigeon-lorawan/include/pigeon_lorawan.h` and implementation/tests; Lua FFI vector tests | New crypto boundary under `src/lib/lorawan/crypto.zig` (or a small native adapter selected by the build); no root-key storage | RFC 4493/AES known answers, 1.0.x key derivation, Join-Request/Data MIC, FRMPayload crypt/decrypt, Join-Accept seal/open, invalid sizes, bad MIC, and output-capacity errors | Independent known-answer vectors match the native Lua oracle; bad verification is constant-time and no secret appears in diagnostics |
| `LUA-COUNTERS` | Lua `lib/lorawan/frame_counter.lua`, session counter policy, and tests `lorawan_frame_counter_test.lua`, `frame_counter_policy_test.lua`, `session_counter_test.lua` | New `src/lib/lorawan/counter.zig`; only pure state input/output, not the Z1 repository | First use including zero, advance, low-word rollover, replay, excessive gap, uint32 exhaustion, invalid width, and downlink allocation | Counter result/error and state delta exactly match Lua; rejected cases preserve the prior counter |
| `LUA-EU868` | Lua `lib/lorawan/eu868.lua`, `rx1_policy.lua`, `eu868_tx_policy.lua`, `eu868_power_policy.lua`; tests `eu868_test.lua`, `rx1_policy_test.lua`, `eu868_toa_test.lua`, `eu868_power_policy_test.lua` | New `src/lib/lorawan/eu868.zig` and `rx1.zig`; policy is pure and clock values are explicit inputs | Data-rate catalog, frequency/power/payload boundaries, RX1 DR/frequency, RX2 defaults, duty-cycle/airtime policy where covered, missed-window and timestamp-wrap cases | Known-answer policy vectors and boundary/error cases match Lua with deterministic typed errors and no mutation of caller state |
| `FIX-BYTES` | Z0 parity ledger rows BYTES-001..004 plus named frame/Semtech/native gaps; fixture contract in Lua parity docs | Z2 fixture additions/adapter and codec tests; Semtech transport remains excluded and its gap remains explicit | Lowercase hex, explicit width, empty/truncated/malformed, EUI, frame, join, and native byte vectors | Repeated Lua export is byte-identical and Zig comparison passes for every Z2-owned fixture; Semtech/native gaps are not silently claimed |
| `FIX-COUNTERS` | Z0 parity ledger rows COUNTERS-001..005 and existing Lua counter fixtures | Counter fixture consumer and `counter.zig` tests | First use, advance, rollover, replay, gap, exhaustion, invalid width, and downlink allocation with before/after state | All accepted/rejected result and state-delta fields match the fixture corpus; no repository transaction claim is made |
| `FIX-CRYPTO` | Z0 parity ledger native/frame gaps; Lua native ABI and protocol vectors; `native_lorawan_ffi_test.lua` and native `test_main.c` | Crypto fixture consumer and crypto tests; fixture generation remains in Lua oracle | AES/CMAC, session keys, MIC, payload encryption, join accept, constant-time compare, malformed sizes, and redaction | Zig output matches the Lua/native known-answer corpus and independent implementation review finds no secret leakage or non-constant-time verification |

## Scope

### Included

- The three proposed pure sub-slices below, once the umbrella is split: protocol
  representation and fixture consumption; counter reconstruction/classification;
  and EU868/RX1 plus MAC/ADR policy.
- New protocol-only Zig modules and focused tests, with the Z0 neutral fixture
  contract extended only for vectors owned by the selected sub-slice.
- A short protocol reference/architecture note documenting public types,
  endian conventions, typed errors, key ownership, and the Lua fixture revision.

### Excluded

- The current umbrella is not approved as one implementation slice: it must be
  split because codecs/crypto, counters, and radio policy have independent
  sources, tests, and review risks.
- Semtech UDP ingress, Basic Station or gateway transport, actor ownership,
  SQLite/session persistence, tenant lookup, join-service process isolation,
  downlink delivery, outbox/application events, and management policy.
- LoRaWAN 1.1 or protocol areas not implemented by the authoritative Lua
  release-0.1/EU868/Class-A profile unless a fixture and explicit decision are
  added; do not infer support from the native ABI alone.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='lorawan|crypto|counter|eu868|rx1|mac|adr'` for the selected sub-slice; `make tagline-host-ci` before its completion |  |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` |  |

## State

- Status: `awaiting_approval`
- Owner review: `pending`
- Last workflow result: `split_proposed`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Codec: non-byte inputs, empty/truncated buffers, invalid widths, unsupported
  MHDR major/MType, invalid EUI/DevAddr, invalid join lengths, invalid CFList,
  FOpts overflow, FPort 0 with FOpts, and output-capacity failure must return a
  typed error without exposing a partial parsed value.
- Crypto: wrong key/nonce/message sizes, malformed join accept, bad MIC,
  invalid direction/counter, output overlap/capacity, and native provider
  failure must fail closed; key bytes must not occur in errors or debug output.
- Counters: nil/first-use, replay, rollover, excessive gap, invalid 16-bit
  input, uint32 exhaustion, and downlink overflow must leave rejected state
  unchanged. There is no durable restart claim in Z2; restart/persistence is
  covered by Z1/Z3 fixtures.
- Radio policy: unsupported region/data rate/frequency/power, invalid RX1
  offset, payload over limit, invalid duty-cycle reservation, missed RX1
  deadline, and concentrator timestamp wrap must be deterministic and side
  effect free. Allocation failures and output ownership are tested at module
  boundaries where Zig allocators are used.

## Remaining limitations

- The requested umbrella is too large for one review: it combines at least
  three independently reviewable protocol boundaries and is marked for split.
- `pigeon-lns-lua/parity/z0/fixtures.json` covers only the Z0 baseline; Z2
  needs a versioned protocol fixture corpus or a fixture adapter before Zig
  parity can be claimed. Existing ledger gaps for frame/native vectors remain
  owner work.
- The Lua native ABI exposes broader 1.1 functionality than the Lua release
  profile; the coding role must not implement or claim unsupported 1.1 behavior
  without an authoritative fixture and decision.
- OpenSSL availability and exact native binding strategy are build questions;
  keep the public Zig API provider-independent and record any platform limitation.

## Proposed slices

- z2-codec-crypto: Port fixture-verified binary/EUI/frame/join codecs and the Lua/native cryptographic boundary with typed errors and secret-safe constant-time MIC verification [ADR-0004 §Z2,ADR-0004 invariants 2,6,7,LUA-CODEC,LUA-CRYPTO,FIX-BYTES,FIX-CRYPTO]
- z2-counters: Port pure FCnt reconstruction, replay/gap/exhaustion policy, and downlink allocation with immutable rejection semantics [ADR-0004 §Z2,ADR-0004 invariants 1,2,LUA-COUNTERS,FIX-COUNTERS]
- z2-eu868-mac-adr: Port pure EU868/RX1 radio policy, MAC command codec, and ADR calculation against Lua fixtures [ADR-0004 §Z2,ADR-0004 invariants 1,2,7,LUA-EU868,FIX-BYTES]
