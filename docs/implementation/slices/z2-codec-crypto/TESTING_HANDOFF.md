RESULT: blocked

## Session

Testing role, correction pass 2 of 10, Codex/GPT-5, 2026-11-16, Europe/Vilnius.

## Changed paths

- `src/lib/lorawan/test/codec_crypto_test.zig`: added all four RFC 4493 CMAC vectors and caller-output immutability tests for invalid codec/crypto requests.
- `docs/implementation/slices/z2-codec-crypto/slice.md`: updated focused and full-host gate results.
- `docs/implementation/slices/z2-codec-crypto/TESTING_HANDOFF.md`: this handoff.

No production code was changed.

## Requirement mapping

- `ADR-0004 §Z2`: Pure package behavior is independently exercised by the focused suite and full host suite; source-boundary search found no SQLite, ZeroMQ, transport, HTTP, or application imports under `src/lib/lorawan`. Evidence: focused and full host tests passed.
- `ADR-0004 invariants 1,2`: Malformed/truncated frames and joins, invalid FPort/FOpts combinations, bad Join-Accept MIC, invalid keys, and invalid output capacities are tested. Rejected builders/open operations preserve caller output. Evidence: focused suite and full host suite passed.
- `ADR-0004 invariant 6`: Public crypto uses Zig-owned slices/arrays and errors; tests cover first/last MIC mismatches and invalid-key output immutability. `ctEqual` XOR-accumulates equal-length bytes and does not use `memcmp` or early-exit equality. Evidence: source inspection plus passing tests.
- `ADR-0004 invariant 7`: Tests cover explicit LE widths, EUI reversal/lowercase hex, MHDR/FCtrl, data/join round trips, malformed lengths, and all four RFC 4493 CMAC vectors. Evidence: focused and full host tests passed.
- `LUA-CODEC`: Binary, EUI/DevAddr, data-frame, Join Request, Join-Accept, and CFList behavior have independent table/round-trip/error coverage. Evidence: focused and full host tests passed; Lua oracle comparison was not observable.
- `LUA-CRYPTO`: AES-CMAC, session-key derivation, MIC generation/verification, payload crypt, and Join-Accept seal/open are exercised, including bad MIC and invalid-size cases. Evidence: focused and full host tests passed; Lua/native byte comparison remains unavailable.
- `FIX-BYTES`: The Z2 fixture corpus is present with lowercase hex and frozen Lua revision metadata. The Lua runner was invoked twice but could not export results because `libpigeon-lorawan` is unavailable.
- `FIX-CRYPTO`: RFC 4493 vectors and Zig crypto known answers pass. Lua/native parity is not proven because the native module cannot be loaded.

## Commands and results

- `sed`/`rg` over `AGENTS.md`, nested `pigeon-lns-lua/AGENTS.md`, slice plan, prior handoffs, ADR-0004/Z2 sources, Lua codec/crypto sources, and parity docs: completed before testing.
- `zig fmt src/lib/lorawan/test/codec_crypto_test.zig`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='crypto known answers'`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='lorawan|binary|eui|frame|join|crypto'`: passed.
- `make tagline-host-ci`: passed; 163/163 host tests passed.
- `rg -n 'sqlite|zmq|uv_|http|@import\\("app/' src/lib/lorawan || true`: passed with no matches.
- `cd pigeon-lns-lua && ./.tools/luvit scripts/z2-fixtures.lua parity/z2/fixtures.json`: failed, exit 255; `libpigeon-lorawan not found; build it (make) or set PIGEON_LORAWAN_LIB`.
- Same Lua fixture command a second time: failed, exit 255 with the same missing native module error; no canonical output was produced or compared.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.

## Findings

1. The corrected production code now compiles and passes the complete host suite. The independent tests added in this pass pass, including all four published RFC 4493 vectors and no-mutation failure cases.
2. The Lua parity acceptance gate remains blocked by the unavailable `pigeon-lns-lua/native/libpigeon-lorawan` module. This is an environment/native build blocker, not a Zig test failure; no parity pass is claimed.
3. Constant-time proof remains source-review evidence plus mismatch-position tests; timing tests are not treated as proof.

## Limitations

- Lua/native fixture parity cannot be verified until `libpigeon-lorawan` is built and loadable. The fixture runner was attempted twice as required.
- No 1.1/rejoin, counters, regional/MAC policy, transport, persistence, actors, or process-isolation behavior was tested; these remain out of scope.

## Next handoff

The slice owner should provide or build the frozen Lua native module and rerun both fixture exports with byte-for-byte canonical comparison. If that external dependency remains unavailable, architecture review can assess the passing Zig evidence but must retain the parity limitation and must not claim `LUA-CODEC`, `LUA-CRYPTO`, `FIX-BYTES`, or `FIX-CRYPTO` oracle parity as closed.
