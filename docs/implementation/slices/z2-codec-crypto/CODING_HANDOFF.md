RESULT: pass

## Session

Coding role, correction pass 2 of 10, Codex/GPT-5, 2026-11-16, Europe/Vilnius.

## Changed paths

- `src/lib/lorawan/binary.zig`
- `src/lib/lorawan/eui.zig`
- `src/lib/lorawan/frame.zig`
- `src/lib/lorawan/join.zig`
- `src/lib/lorawan/cmac.zig`
- `src/lib/lorawan/crypto.zig`
- `src/lib/lorawan/test/codec_crypto_test.zig`
- `src/test_root.zig`
- `pigeon-lns-lua/parity/z2/fixtures.json`
- `pigeon-lns-lua/scripts/z2-fixtures.lua`
- `docs/reference/lorawan-codec-crypto.md`
- Generated navigation: `docs/CONTENTS.md`, `docs/reference/README.md`
- This handoff: `docs/implementation/slices/z2-codec-crypto/CODING_HANDOFF.md`

The testing role had changed `src/test_root.zig` outside its role scope. I retained its six Lorawan imports because registering the production package and its focused tests is required by this slice, and verified the registration through the full host suite.

## Requirement mapping

- `ADR-0004 §Z2`: The standalone pure `src/lib/lorawan` package implements the scoped codec and crypto surface. `make tagline-host-ci` passes; the package-boundary search found no application, transport, database, actor, or HTTP imports.
- `ADR-0004 invariants 1,2`: Decode/build/crypto operations validate lengths and field combinations before publishing results; Join-Accept open copies output only after MIC verification; rejected frame builds and failed opens leave caller buffers unchanged. Focused tests pass. The correction also fixed a production derivation discriminator omission and a malformed 15-byte FOpts integer overflow.
- `ADR-0004 invariant 6`: Public crypto APIs use Zig-owned slices, arrays, enums, and errors only; keys are caller-owned and not retained or formatted. `ctEqual` XOR-accumulates all equal-length bytes and has no early-exit byte comparison. First/last mismatch tests pass; source review found no `memcmp` or secret diagnostics.
- `ADR-0004 invariant 7`: Binary widths are explicit little-endian, EUI wire conversion reverses bytes and emits lowercase hex, and frame/join codecs preserve typed malformed-input errors. Focused codec tests and the RFC 4493 CMAC vector pass; the frozen Lua fixture corpus retains lowercase hex and revision metadata.
- `LUA-CODEC`: `binary.zig`, `eui.zig`, `frame.zig`, and `join.zig` cover widths, bitfields/MHDR/FCtrl, EUI/DevAddr, data frames, Join Request, Join-Accept, and CFList. Focused Lorawan tests pass.
- `LUA-CRYPTO`: `crypto.zig` and `cmac.zig` cover AES-128/CMAC, corrected 1.0.x session-key derivation, Join-Request/data MIC, FRMPayload crypt, and 1.0.x Join-Accept seal/open. Targeted and full host tests pass. Lua/native byte-for-byte execution remains unavailable because the native module is not built.
- `FIX-BYTES`: `pigeon-lns-lua/parity/z2/fixtures.json` and `scripts/z2-fixtures.lua` provide the Z2 corpus/runner for u24, EUI, and codec/crypto parity metadata. Both runner invocations were attempted in this pass and failed before export due to the unavailable native module; no parity pass is claimed.
- `FIX-CRYPTO`: The RFC 4493 empty CMAC known answer is in the fixture corpus and independently passes in Zig; corrected session-key and crypto round-trip/mismatch tests pass. Native Lua comparison remains blocked by the pre-existing native build/toolchain issue.

## Commands and results

- `sed -n ... AGENTS.md`, skill files, docs indexes, slice plan, and prior handoffs: completed; correction findings were read before editing.
- `zig fmt src/lib/lorawan/crypto.zig src/lib/lorawan/join.zig src/lib/lorawan/frame.zig src/lib/lorawan/test/codec_crypto_test.zig src/test_root.zig`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='crypto known answers'`: passed after fixing the session-key derivation discriminator.
- `make tagline-host-test TAGLINE_TEST_FILTER='lorawan|binary|eui|frame|join|crypto'`: passed.
- `make tagline-host-ci`: passed, exit 0.
- `rg -n '@import...|sqlite|zmq|uv_|http|logger|app/' src/lib/lorawan || true`: passed with no forbidden boundary matches.
- `./.tools/luvit scripts/z2-fixtures.lua parity/z2/fixtures.json` from `pigeon-lns-lua`: failed twice, exit 255, before export with `libpigeon-lorawan not found; build it (make) or set PIGEON_LORAWAN_LIB`.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.

## Findings

- Resolved testing handoff finding 1: both ignored `aes128Cmac` error unions now use `try`.
- Resolved testing handoff finding 2: Join Request output length is computed in a runtime-safe `usize` conditional.
- Resolved an additional production bug exposed after compilation: `deriveSessionKeys10x` now sets discriminator `0x01` before NwkSKey AES, while AppSKey uses `0x02`.
- Resolved an additional malformed-input bug exposed by full CI: frame FOpts length arithmetic now widens the `u4` length before adding to the payload minimum, returning `TruncatedFopts` instead of overflowing.
- The test role's `src/test_root.zig` scope violation was reviewed and retained as necessary slice registration; no unrelated testing-role production changes were found.
- The Lua/native fixture runner remains blocked by the nested repository's unavailable native module. This is reported rather than papered over.

## Limitations

- Lua/native parity was not observed in this session because `libpigeon-lorawan` is unavailable; the prior native `make` failure involved incompatible/invalid object files. Zig tests are not a substitute for that oracle comparison.
- No 1.1, rejoin, counter, regional, MAC, transport, persistence, actor, or process-isolation behavior is included.
- Full host CI is the project gate and passes; the native Lua build remains an external follow-up for fixture parity.

## Next handoff

The testing role should rerun its independent tests against the corrected production code, especially the 1.0.x session-key known answer and malformed 15-byte FOpts case. The architecture role should review the corrected derivation discriminator, widened FOpts arithmetic, Join-Accept layout, local CMAC against RFC 4493, and constant-time comparison. Neither role should claim Lua/native parity until the native module can be built and both canonical fixture exports succeed.
