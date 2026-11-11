RESULT: pass

## Session

Architecture review role, correction pass 5 of 10, Codex (model not exposed), 2026-11-11.
Reviewed the complete change against `db1ecbb9e7c22c2a528c51e3d2cda6b7606bb9b1`,
the slice plan, ADR-003, repository guidance, and all earlier pass handoffs.
The three blocking findings from pass 4 are corrected and no blocking finding
remains.

## Changed paths

- `docs/implementation/slices/outbox-transport-adapters/slice.md` — updated
  the review state for the passing correction pass.
- `docs/implementation/slices/outbox-transport-adapters/ARCHITECTURE_HANDOFF.md`
  — this handoff only.

No production code or tests were edited.

## Requirement mapping

- `ADR-003 Transport interface,slice 4`: `src/app/outbox/transport.zig`
  defines the synchronous application-owned contract over a borrowed claimed
  event and explicit `acknowledged`, `retryable`, and `permanent` results.
  `src/app/outbox/mock.zig` deep-copies all event identity, lease,
  destination, and payload fields. Contract and mock tests pass, including
  post-call mutation/lifetime checks; no adapter has a database handle or
  acknowledges SQLite state.
- `ADR-003 Transport interface,slice 4`: `src/app/outbox/mqtt.zig` uses MQTT
  3.1.1 QoS 1, acknowledges only after accepted CONNACK and matching PUBACK,
  classifies broker refusal and invalid destinations as permanent, and
  classifies protocol/I/O/timeout failures as retryable. The focused tests
  cover fragmented I/O, malformed/truncated responses, wrong PUBACK IDs,
  refusal, cleanup, and NUL/wildcard destination rejection before opening a
  stream.
- `ADR-003 Transport interface,slice 4`: `src/app/outbox/http.zig` maps
  validated cleartext destinations to POST requests with binary payload and
  stable identity headers. Only a valid 2xx status line acknowledges; 408,
  429, 5xx, timeout, and connection/I/O failures are retryable, while
  malformed destinations, unsupported schemes, control-character injection,
  and other 3xx/4xx responses are permanent. Focused tests cover exact
  mapping, binary/empty payloads, fragmented I/O, malformed status lines,
  validation-before-factory, status classes, timeout, and cleanup.

## Commands and results

- `make tagline-host-test TAGLINE_TEST_FILTER='outbox transport|MQTT publisher|MQTT rejects invalid|MQTT classifies|HTTP publisher|HTTP preserves|HTTP classifies|HTTP acknowledges|HTTP rejects|mock transport'` — passed, exit 0.
- `make tagline-host-test` — passed, exit 0.
- `make tagline-host-ci` — passed, exit 0.
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig fmt --check build.zig src` — passed, exit 0.
- `git diff --check db1ecbb9e7c22c2a528c51e3d2cda6b7606bb9b1` — passed, exit 0.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` — passed: `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/outbox-transport-adapters/CODING_HANDOFF.md` — passed: `RESULT: pass`.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/outbox-transport-adapters/TESTING_HANDOFF.md` — passed: `RESULT: pass`.

## Findings

None. The pass-4 findings were observed as fixed in the current tree:

- `http.zig` requires the status-line delimiter after the three-digit code.
- `http.zig` rejects control/whitespace injection in URL components and
  identity header values before the stream factory is called.
- `mqtt.zig` rejects NUL bytes in topics before opening a stream.

## Limitations

- Deterministic injected streams were used; no real broker or external HTTP
  service was contacted, as required by the slice.
- No production socket factory, relay loop, retry/backoff policy, database
  acknowledgement, TLS, authentication, or allocation-failure injection is
  in scope.
- HTTP intentionally supports cleartext `host[:port]/path` authorities and
  excludes IPv6 literal authorities; byte-level MQTT UTF-8 validation beyond
  NUL is delegated to the endpoint as documented by the adapter.
- No UI paths changed, so `cd ui && npm test` does not apply. No crapper
  configuration or executable is present, so no crapper gate was run.

## Next handoff

The slice is ready for the slicer post-review gates and owner review. The next
relay slice must publish after the claim transaction commits and conditionally
acknowledge with the stable `event_id` and `lease_token`; those operations are
intentionally not implemented here.
