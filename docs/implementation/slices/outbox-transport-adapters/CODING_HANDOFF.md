RESULT: pass

## Session

Coding role, correction pass 5 of 10, Codex (model not exposed), 2026-11-11.
Addressed all three blocking findings from the pass-4 architecture review and
reran the focused and repository-wide validation.

## Changed paths

- `src/app/outbox/http.zig` — rejects control/whitespace injection in URL
  components and event identity headers; requires the HTTP status-line space
  delimiter before acknowledging a response.
- `src/app/outbox/mqtt.zig` — rejects NUL bytes in MQTT topics and documents
  the byte-level UTF-8 validation boundary.
- `src/app/outbox/outbox_test.zig` — regressions for NUL topics, malformed URL
  fields, control-character header values, and no-stream-open behavior.
- `docs/implementation/slices/outbox-transport-adapters/CODING_HANDOFF.md`
  — this handoff.

## Requirement mapping

- `ADR-003 Transport interface,slice 4`: `transport.zig` retains the
  application-owned synchronous contract over a borrowed claimed event and
  explicit acknowledged/retryable/permanent results; no adapter owns SQLite
  acknowledgement. Existing contract/mock tests and the full host suite pass.
- `ADR-003 Transport interface,slice 4`: `mqtt.zig` remains MQTT 3.1.1 QoS 1,
  acknowledging only after accepted CONNACK and matching PUBACK. NUL topics,
  wildcards, connection failures, malformed responses, timeouts, and I/O
  failures are covered by permanent/retryable tests with cleanup evidence.
- `ADR-003 Transport interface,slice 4`: `http.zig` maps validated cleartext
  destinations to POST requests with binary payload and stable identity
  headers; only valid 2xx responses acknowledge. Status lines now require the
  protocol, three-digit code, and required separator. URL/header control
  characters are permanent failures before factory invocation; timeout,
  connection, malformed response, retryable status, permanent status, and
  cleanup tests pass.

## Commands and results

- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig fmt src/app/outbox/http.zig src/app/outbox/mqtt.zig src/app/outbox/outbox_test.zig` — passed (exit 0).
- `make tagline-host-test TAGLINE_TEST_FILTER='outbox transport|MQTT publisher|MQTT rejects invalid|MQTT classifies timeout|HTTP publisher|HTTP preserves|HTTP classifies|HTTP acknowledges|HTTP rejects|mock transport'` — passed (exit 0).
- `make tagline-host-test` — passed (exit 0).
- `make tagline-host-ci` — passed (exit 0).
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig fmt --check build.zig src` — passed (exit 0).
- `git diff --check` — passed (exit 0).
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` — passed: `{"errors":0,"issues":[],"ok":true,"warnings":0}`.

## Findings

- Previous finding 1 resolved: `parseStatus` rejects `HTTP/1.1 200\r\n` and
  other missing-delimiter lines as retryable; the regression is in the
  existing status-line test set.
- Previous finding 2 resolved: URL authority/path and event identity header
  values reject bytes `<= 0x20` and DEL before the stream factory is called;
  focused tests assert permanent classification, no close, and no emitted
  bytes.
- Previous finding 3 resolved: MQTT topic validation rejects NUL and documents
  that broker-side UTF-8 validation remains outside this adapter's byte-level
  seam; the focused test confirms no stream is opened.

## Limitations

- No production socket factory, relay loop, retries/backoff, database
  acknowledgement, TLS, authentication, or external broker/service is added.
- Deterministic injected streams cover protocol behavior; no real broker or
  external HTTP service was used.
- HTTP supports cleartext `host[:port]/path` authorities and excludes IPv6
  literal authorities by design. Non-ASCII UTF-8 validation remains delegated
  to the protocol endpoint.
- No UI paths changed, so `cd ui && npm test` does not apply. No crapper
  configuration or executable is present in this repository.

## Next handoff

The testing role should independently verify the three corrected regressions
and rerun the focused/full host checks. The architecture role should review
the validation boundaries and run its required docs and architecture checks.
