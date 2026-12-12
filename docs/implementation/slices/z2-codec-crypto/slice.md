# Implementation slice: z2-codec-crypto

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

</details>
<!-- docs-nav:end -->

## Objective

Implement pure Zig binary, EUI, frame, join, and provider-independent cryptographic behavior with Lua parity fixtures and constant-time verification.

## Requirement IDs

ADR-0004 §Z2,ADR-0004 invariants 1,2,6,7,LUA-CODEC,LUA-CRYPTO,FIX-BYTES,FIX-CRYPTO

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| `ADR-0004 §Z2` | [`docs/adr/0004-pigeon-lns-zig-rewrite.md`](../../../adr/0004-pigeon-lns-zig-rewrite.md), the Z2 section of [`pigeon-lns-zig-rewrite/ADR-001-zig.md`](../../../../pigeon-lns-zig-rewrite/ADR-001-zig.md), and the Z2 protocol ticket | New pure protocol package under `src/lib/lorawan/`; fixture adapter/corpus under `pigeon-lns-lua/parity/z2/`; test-root imports in `src/test_root.zig` | Focused Zig tests for every public codec/crypto operation plus Lua/Zig fixture comparison | Host focused tests and fixture comparison pass; source inspection confirms no SQLite, actor, transport, HTTP, or application-policy imports | 
| `ADR-0004 invariants 1,2` | ADR-0004 invariants; Lua security requirements and crypto/frame sources | `src/lib/lorawan/frame.zig`, `join.zig`, and `crypto.zig`; no durable state or repository integration | Bad MIC, malformed frame/join, invalid lengths, and failed crypto operations produce no parsed/verified value and do not mutate caller state | Rejected input has typed errors and unchanged before/after state in tests; verification is completed before any caller-visible authenticated result | 
| `ADR-0004 invariant 6` | ADR-0004 invariant 6; [`pigeon-lns-lua/AGENTS.md`](../../../../pigeon-lns-lua/AGENTS.md); Lua crypto boundary and native ABI rules | Provider-independent `src/lib/lorawan/crypto.zig`; caller-owned key/message buffers only; no logging/events or root-key persistence | API/source review, secret-redaction checks, invalid-key/size tests, and constant-time comparison review | Crypto API has no provider-specific public types, does not retain or format keys, and MIC verification uses a constant-time equality primitive | 
| `ADR-0004 invariant 7` | ADR-0004 invariant 7; [`pigeon-lns-lua/docs/rewrite/PARITY.md`](../../../../pigeon-lns-lua/docs/rewrite/PARITY.md); Lua wire-order and protocol specification | `binary.zig`, `eui.zig`, `frame.zig`, `join.zig`, `crypto.zig`, and versioned Z2 fixtures | Exact lowercase wire hex, explicit integer widths, endian, round-trip, malformed, and unsupported-value vectors | Repeated Lua export is byte-identical and every Z2-owned fixture result/error matches Zig exactly | 
| `LUA-CODEC` | Lua `lib/lorawan/{binary,eui_validator,frame,join}.lua`; [`docs/SPEC.md`](../../../../pigeon-lns-lua/docs/SPEC.md); frame-codec area | New `src/lib/lorawan/{binary,eui,frame,join}.zig`; no caller integration | `lorawan_binary_test.lua`, `eui_value_test.lua`, `lorawan_frame_codec_test.lua`, and `lorawan_join_codec_test.lua` as oracle cases; corresponding Zig table tests | u8/u16/u24/u32 LE, bitfields/MHDR/FCtrl, EUI/DevAddr reversal, data-frame and join request/accept/CFList parse/build vectors and negative cases match Lua | 
| `LUA-CRYPTO` | Lua `lib/lorawan/crypto.lua`; [`docs/lorawan/implementation/areas/crypto.md`](../../../../pigeon-lns-lua/docs/lorawan/implementation/areas/crypto.md); native `pgl_*` header/implementation and FFI tests | New provider-independent `src/lib/lorawan/crypto.zig`; implementation may select a private crypto backend but public types remain Zig-owned | `lorawan_crypto_service_test.lua`, `native_lorawan_ffi_test.lua`, `join_crypto_port_test.lua`, `uplink_crypto_port_test.lua`, and `downlink_crypto_port_test.lua` oracle vectors | AES/CMAC, 1.0.x session keys, Join-Request MIC/verify, data MIC/verify, FRMPayload crypt, and 1.0.x Join-Accept seal/open match known answers and reject invalid inputs without secret leakage | 
| `FIX-BYTES` | Z0 ledger BYTES-001..004 plus its explicit frame/native gaps; parity fixture contract | Versioned `pigeon-lns-lua/parity/z2/fixtures.json` and its Lua exporter/runner; Zig fixture consumer/tests | Known-answer bytes, empty/truncated buffers, invalid hex/widths, EUI/DevAddr, MHDR/FCtrl, frame and join round trips; no Semtech transport vectors | Lua runner succeeds twice with identical canonical JSON; Zig consumes the same fixtures and matches result/error categories; Semtech transport remains explicitly out of scope | 
| `FIX-CRYPTO` | Z0 parity contract; Lua/native crypto vectors; RFC 4493 and LoRaWAN 1.0.4 crypto sections used by the Lua implementation | Z2 crypto fixture corpus and `src/lib/lorawan/crypto.zig` tests | AES-128/CMAC known answers, key derivation, join/data MIC, payload encryption, Join-Accept, bad MIC, invalid sizes/capacity, and secret-redaction cases | Lua/native oracle and Zig outputs match byte-for-byte; mismatch positions are covered; constant-time equality is evident from the implementation review and no key material appears in diagnostics | 

## Scope

### Included

- A standalone, pure `src/lib/lorawan` package for binary primitives, EUI/DevAddr conversion, LoRaWAN 1.0.4 data/join frame structure, Join-Accept body/CFList values, and provider-independent cryptographic operations.
- Typed, fail-closed errors and owned outputs for malformed/truncated inputs, invalid widths/lengths, unsupported frame values, output-capacity failures, bad MICs, and crypto backend failures. Successful structural decoding is not authentication.
- Lua-parity fixture additions for this slice only, using the Z0 canonical JSON contract and synthetic non-secret vectors. The fixture runner must preserve lowercase hex, explicit widths, null-versus-absent fields, and frozen Lua revision metadata.
- Constant-time MIC comparison, caller-owned key buffers, and a public API that does not expose a crypto-provider handle or retain key material. The implementation may use a private backend, but callers depend only on pure Zig types and errors.
- Focused Zig tests and source-boundary checks. Add a concise protocol reference/architecture note only if the new public package needs a documented convention; keep the Lua parity ledger/fixture revision as the source of compatibility facts.

### Excluded

- Frame-counter reconstruction/allocation and replay/gap/exhaustion policy (`z2-counters`), EU868/RX1 timing, MAC commands, and ADR (`z2-eu868-mac-adr`). This slice supplies the frame/crypto primitives they consume but does not own stateful counter or regional policy.
- Semtech UDP/Basic Station transport, gateway routing, tenant/device/session lookup, SQLite/KV repositories, actors, HTTP, outbox/application events, durable mutation, and join-service process isolation. Root-key isolation is represented as an API/redaction boundary here and is integrated in Z4.
- LoRaWAN 1.1, rejoin, proprietary-frame semantics, unsupported regions, and any behavior not covered by the frozen Lua 1.0.4/EU868/Class-A/OTAA profile and an approved fixture. Do not infer support from the broader native header.
- Changing the authoritative Lua implementation or claiming the existing Z0 frame/Semtech/native gaps are closed without new fixture evidence.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | N/A: no `ui/` changes in scope |
| Focused Zig behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='lorawan|binary|eui|frame|join|crypto'` | PASS: focused Lorawan codec/crypto suite passed after correction pass; added RFC 4493 vectors and failure immutability cases |
| Lua parity fixtures | fixture corpus/runner changes | `cd pigeon-lns-lua && ./.tools/luvit scripts/z2-fixtures.lua parity/z2/fixtures.json` twice, then compare canonical output byte-for-byte | BLOCKED: both runs fail before export because `libpigeon-lorawan` native module is unavailable |
| Full host verification | before slice completion | `make tagline-host-ci` | PASS: 163/163 host tests passed |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | PASS: `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

## State

- Status: `blocked`
- Owner review: `pending`
- Last workflow result: `testing-blocked`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Binary/codec: empty and truncated buffers; invalid hex and integer widths; overflow; unsupported MHDR major/MType; invalid EUI/DevAddr; data-frame fixed-header truncation; FOpts length beyond input; FOpts overflow; FPort 0 with FOpts; absent versus zero-length FPort/FRMPayload; invalid join request/body lengths; invalid CFList length/type/frequency; and output-capacity/allocation failure. Every failure returns a typed error and publishes no partial parsed/build result.
- Crypto: wrong key/message/nonce sizes; embedded zero bytes; invalid direction; invalid frame counter inputs; output overlap where not allowed; insufficient output capacity; failed provider operation; malformed Join-Accept; bad Join-Request/data MIC; and wrong-key verification. Verification must fail closed, leave supplied buffers/state unchanged, and avoid key bytes in errors or test diagnostics.
- Constant-time verification: test equal MICs and mismatches at the first and last byte, and review the comparison implementation/API to ensure it does not branch on mismatch position or call ordinary `memcmp`/early-exit equality. Timing tests are not treated as proof by themselves.
- Ownership/lifecycle: output buffers are owned or explicitly borrowed for the call; key/input pointers are never retained; allocator failures are covered where allocation is used; repeated calls and deinitialization of any private backend are safe. No SQLite, actor, transport, or process restart behavior is claimed here.
- Restart/redelivery: the pure package has no durable state to restart. Z1/Z3/Z4/Z5 own persistence, actor recovery, join-process isolation, and retry identity; the slice must document this boundary rather than add a fake restart test.

## Remaining limitations

- The authoritative Lua revision is frozen by Z0 as `16393b43b014ee6d48e0d7284a2ab56bae0c3893`; the separate remote Zig project named by ADR-0004 remains unavailable. Fixture parity proves behavior against Lua, not target qualification or the remote project's capabilities.
- The current tree has no `src/lib/lorawan` package, so exact Zig API names, error-set granularity, and private crypto backend are implementation decisions for coding, constrained by the Lua/native contracts and this plan. Do not add a new ADR unless those constraints require changing the supported profile or key boundary.
- Z0 explicitly leaves frame/native byte-vector gaps. Coding must add only the codec/crypto vectors owned here and preserve transport/native-runner gaps in the ledger; unresolved fixture-generation/toolchain issues must be reported rather than papered over.
- The Lua native header exposes broader 1.1 APIs than the frozen release profile. Any 1.1 or rejoin support requires a separate requirement and fixture decision; it is not part of this acceptance gate.
- The `ui` test gate does not apply because no `ui/` files or browser behavior are in scope.
