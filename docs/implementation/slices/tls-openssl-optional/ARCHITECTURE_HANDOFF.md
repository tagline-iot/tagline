RESULT: pass

## Session

Architecture review role, correction pass 2 of 10, Codex (model not exposed), 2026-11-06.

## Changed paths

- `docs/implementation/slices/tls-openssl-optional/ARCHITECTURE_HANDOFF.md`
- `docs/implementation/slices/tls-openssl-optional/slice.md`

No production code or tests were changed. The slice plan state was updated to
record the passing owner review.

## Requirement mapping

- `TLS-OPENSSL-OPTIONAL-1`: `build.zig` performs a default `pkg-config
  --exists openssl` capability probe, supports deterministic `-Dopenssl=false`,
  defines `TAGLINE_HAS_OPENSSL` for the C shim, and links `ssl`/`crypto` only
  when the capability is enabled. The C transport excludes OpenSSL headers and
  symbols in the disabled configuration, while the existing plaintext MQTT and
  HTTP paths remain available. A TLS-configured listener returns
  `TlsUnavailable` when disabled; `src/app/server.zig` preserves that error and
  `src/main.zig` reports an explicit startup failure instead of downgrading to
  plaintext. Evidence: the coding and testing handoffs record passing enabled
  and disabled focused suites, disabled executable symbol inspection, enabled
  TLS integration, and full host CI. The reviewed source preserves the lib/app
  dependency direction and the listener ownership/deinit conventions.

## Commands and results

- `sed -n '1,240p' AGENTS.md` and the complete dokku skill: passed; repository
  and documentation instructions were read.
- `sed` of `docs/README.md`, `docs/memory/README.md`, the slice plan, all prior
  slice handoffs, and `docs/plans/mqtt-native-tls-contract.md`: passed; the
  requirement source and previous correction findings were reviewed.
- `git diff 2b6e73308b4f9602a76ef576cb180bf1dbbca04d`: inspected the complete
  slice-relative tree; the correction changes are in `build.zig` and
  `src/app/server.zig`.
- `make tagline-host-test TAGLINE_TEST_FILTER='TLS'`: passed, exit 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed, exit 0, `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check 2b6e73308b4f9602a76ef576cb180bf1dbbca04d`: reported only
  pre-existing trailing whitespace in `docs/plans/mqtt-native-tls-contract.md`,
  which is outside this slice's changes; no correction-slice whitespace issue
  was introduced.
- `PKG_CONFIG_LIBDIR=/nonexistent ZIG_LOCAL_CACHE_DIR=/tmp/tagline-zig-local-arch-pass2 ZIG_GLOBAL_CACHE_DIR=/tmp/tagline-zig-global-arch-pass2 zig build -Dsrc-dir=src/ -Doptimize=Debug -Dopenssl=true`: did not complete; the separate unconditional `libzmq` dependency could not be found before the no-OpenSSL executable was produced. This is not used as passing evidence. The testing and coding handoffs provide the valid deterministic `-Dopenssl=false` build evidence.

## Findings

- No blocking findings remain. The previous correction findings are resolved:
  `runAllowFail` now treats a successful probe as enabled and a failed probe as
  disabled, and `TlsUnavailable` is propagated through MQTT startup to the
  explicit main-process log path.
- Follow-up: `pkg-config --exists` is intentionally the documented host/build
  capability probe, but cross-target packaging and stale/broken pkg-config
  metadata are not independently simulated. A future portability change could
  add a target-aware compile/link probe; this slice's contract explicitly leaves
  cross-target packaging policy out of scope.
- Follow-up: invalid TLS certificate setup closes the initialized libuv listener
  asynchronously; normal application error unwinding drains closed handles,
  while the direct unit test does not exercise a subsequent loop iteration.
  This does not affect the verified startup behavior, but a future transport
  test could assert failed-listener cleanup after running the loop.

## Limitations

- OpenSSL-enabled and deterministic `-Dopenssl=false` modes were verified by the
  independent testing role; a natural missing-system-OpenSSL simulation was not
  independently completed in this session because the unrelated `libzmq`
  dependency failed first.
- Cross-target OpenSSL packaging and detection were not verified.
- The repository already contains trailing whitespace in the prior slice's
  contract document; dokku accepts it and this slice did not introduce it.

## Next handoff

The owner may review the passing slice. Before merge, retain the documented
pre-merge limitation that target-specific OpenSSL packaging is unverified; no
architecture correction is requested.
