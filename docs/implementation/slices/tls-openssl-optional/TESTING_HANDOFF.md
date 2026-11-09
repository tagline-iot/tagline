RESULT: pass

## Session

Independent testing role, correction pass 2 of 10, Codex (model not exposed), 2026-11-06.

## Changed paths

- `docs/implementation/slices/tls-openssl-optional/TESTING_HANDOFF.md`

No tests, fixtures, or production files were changed. The current tree was
inspected against `git diff 2b6e73308b4f9602a76ef576cb180bf1dbbca04d`; the
correction changes are in `build.zig` and `src/app/server.zig`.

## Requirement mapping

- `TLS-OPENSSL-OPTIONAL-1`: OpenSSL is conditionally detected and linked;
  `-Dopenssl=false` builds the plaintext-capable executable without OpenSSL
  libraries or unresolved TLS symbols, while the enabled build supports TLS.
  A TLS listener configured in the disabled build returns `TlsUnavailable`
  rather than downgrading to plaintext. Evidence: both focused TLS suites,
  disabled executable build and static inspection, full host CI, and the live
  integration all passed.
- Error and lifecycle coverage: the focused TCP test covers TLS setup failure
  before binding; the live integration covers valid TLS handshakes, a peer
  closing during setup, invalid certificate material, one-sided certificate/
  key configuration, plaintext MQTT startup, HTTP health behavior, and
  rejection of non-TLS bytes on the TLS listener. The script passed and
  cleaned up its temporary process/files.

## Commands and results

- `make tagline-host-test TAGLINE_TEST_FILTER='TLS'`: passed, exit 0.
- `env ZIG_LOCAL_CACHE_DIR=/tmp/tagline-zig-local-no-tls-pass2 ZIG_GLOBAL_CACHE_DIR=/tmp/tagline-zig-global-no-tls-pass2 zig build test -Dsrc-dir=src/ -Doptimize=Debug -Dopenssl=false -Dtest-filter='TLS'`: passed, exit 0.
- `env ZIG_LOCAL_CACHE_DIR=/tmp/tagline-zig-local-tls-pass2b ZIG_GLOBAL_CACHE_DIR=/tmp/tagline-zig-global-tls-pass2b zig build test -Dsrc-dir=src/ -Doptimize=Debug -Dopenssl=true -Dtest-filter='TLS'`: passed, exit 0.
- `env ZIG_LOCAL_CACHE_DIR=/tmp/tagline-zig-local-no-tls-exe-pass2 ZIG_GLOBAL_CACHE_DIR=/tmp/tagline-zig-global-no-tls-exe-pass2 zig build -Dsrc-dir=src/ -Doptimize=Debug -Dopenssl=false`: passed, exit 0.
- Disabled executable `otool -L zig-out/bin/tagline` and `nm -u zig-out/bin/tagline` checks: passed; no `ssl`/`crypto` libraries or OpenSSL/TLS unresolved symbols.
- `env ZIG_LOCAL_CACHE_DIR=/tmp/tagline-zig-local-tls-exe-pass2 ZIG_GLOBAL_CACHE_DIR=/tmp/tagline-zig-global-tls-exe-pass2 zig build -Dsrc-dir=src/ -Doptimize=Debug -Dopenssl=true && tests/mqtt_tls_integration.sh`: passed, exit 0; output included `mqtt TLS integration: PASS`.
- `make tagline-host-ci`: passed, exit 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed with `errors: 0`, `issues: []`, `ok: true`, `warnings: 0`.
- `git diff --check`: passed, exit 0.

## Findings

- The corrected `runAllowFail` probe behaves as intended in this environment:
  a successful `pkg-config --exists openssl` probe enables the capability, and
  the explicit `-Dopenssl=false` mode disables it deterministically.
- The corrected MQTT startup path preserves `TlsUnavailable`; the no-OpenSSL
  focused test observed the explicit error instead of a plaintext fallback.
- No production correction is requested.

## Limitations

- Separate physical simulations of headers-present/libraries-missing and
  libraries-present/headers-missing were not run; the deterministic
  `-Dopenssl=false` mode covers the absent-capability behavior without
  changing host libraries.
- Cross-target OpenSSL packaging and detection were not verified.

## Next handoff

The architecture role should review the conditional build/linking and the
explicit `TlsUnavailable` propagation, retaining the passing dual-mode,
integration, full-CI, and docs-gate evidence above.
