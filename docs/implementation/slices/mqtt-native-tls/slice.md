# Implementation slice: mqtt-native-tls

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
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Add native OpenSSL TLS termination to the MQTT TCP listener while keeping HTTP unchanged.

## Requirement IDs

MQTT-TLS-1,MQTT-TLS-2,MQTT-TLS-3

## Scope and source of truth

The authoritative contract is [docs/plans/mqtt-native-tls-contract.md](../../../plans/mqtt-native-tls-contract.md). It does not repeat the generated requirement IDs, so the mapping below groups its explicit configuration, transport, and HTTP-preservation clauses into `MQTT-TLS-1` through `MQTT-TLS-3`; no behavior beyond that contract is implied.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| MQTT-TLS-1 | Contract Goal and Scope: `TAGLINE_TLS_CERT` and `TAGLINE_TLS_KEY` are required together; neither means plaintext MQTT on default port 1883; one-sided configuration fails before listeners start. | Configuration and composition: `src/app/config.zig`, `src/app/server.zig`, `src/main.zig`; transport mode selection in `src/lib/tcp/tcp.zig`. | Extend config tests for absent/both/one-sided values, ownership/deinit, and default MQTT port; add startup wiring coverage proving invalid TLS config prevents listener creation. | `make tagline-host-test TAGLINE_TEST_FILTER='TLS'` passes, including assertions for both configuration modes and the one-sided error. |
| MQTT-TLS-2 | Contract Scope/Risks/Done when: both paths enable native OpenSSL termination before the MQTT callback; OpenSSL is a system host dependency; handshake, encrypted I/O, and cleanup must work. | `src/lib/tcp/tcp.zig`, `src/lib/uv.zig`, `src/cshim/lw_uv.h`, `src/cshim/lw_uv.c`, `build.zig`, plus MQTT transport tests. Keep TLS state and encrypted buffering in the reusable transport boundary; keep MQTT meaning in `src/app/mqtt/handler.zig`. | Add focused transport/integration coverage with a generated self-signed certificate: successful TLS handshake and MQTT callback delivery, plaintext mode, invalid certificate/key startup failure, handshake failure/peer close, partial nonblocking reads/writes, and listener/connection cleanup. | `make tagline-host-ci` passes and a local TLS client (`openssl s_client` or an equivalent test client) completes a handshake against the TLS-enabled MQTT listener and receives the expected transport-level behavior. |
| MQTT-TLS-3 | Contract Goal/Scope/Done when: HTTP behavior is unchanged and HTTP does not consume the MQTT TLS settings. | `src/app/server.zig` composition plus existing HTTP implementation under `src/lib/http/`; configuration invariant in `src/app/config.zig`. No HTTP transport change is intended. | Preserve existing HTTP tests; add/extend a regression check that HTTP still starts and serves its existing plaintext request path while MQTT TLS is enabled, and that HTTP defaults/bind address are unchanged. | `make tagline-host-ci` passes with the HTTP regression test, and an HTTP request to the configured listener remains successful while `TAGLINE_TLS_CERT`/`TAGLINE_TLS_KEY` are set. |

## Scope

### Included

- Native OpenSSL termination for the MQTT TCP listener, including the nonblocking handshake and encrypted read/write path in the shared TCP shim.
- `TAGLINE_TLS_CERT`/`TAGLINE_TLS_KEY` loading, all-or-none validation, ownership, startup failure propagation, and the existing plaintext fallback.
- Host build/link configuration for system OpenSSL, with the supported host-only constraint documented in the contract.
- Focused MQTT TLS tests and an HTTP regression check proving the HTTP listener remains unchanged.
- Updating `docs/plans/mqtt-native-tls-contract.md` from in-progress to the observed completion state after the implementation and gates pass.

### Excluded

- MQTT protocol parsing/business behavior in `src/app/mqtt/handler.zig`; the current handler is intentionally a placeholder.
- Any HTTP TLS termination or changes to HTTP routing/transport behavior; HTTP is an invariant/regression surface only.
- MQTT protocol parsing or authentication changes in `src/app/mqtt/handler.zig`.
- Certificate renewal, client-certificate authentication, cipher-policy design, or deployment packaging; these are explicitly out of scope in the contract.
- Cross-compilation/embedded-target OpenSSL support beyond documenting that this contract is a host-system dependency; do not silently fall back to plaintext when TLS is requested.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: this slice changes no UI files. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='TLS'`; `make tagline-host-ci`; `tests/mqtt_tls_integration.sh` | Pass: focused tests, full CI, OpenSSL handshake, plaintext rejection, invalid PEM and one-sided startup rejection, and unchanged HTTP behavior all passed. The current placeholder MQTT handler provides no externally observable application callback result; partial-write behavior remains a limitation. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}`. |

## State

- Status: `ready_for_owner_review`
- Owner review: `pass`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

The implementation and tests must explicitly cover: missing or unreadable certificate/key files; one-sided configuration; OpenSSL context and handshake failure; plaintext or malformed client input to a TLS listener; partial reads/writes and retryable nonblocking operations; listener startup failure; connection shutdown during handshake; listener and per-connection cleanup; and HTTP startup/request behavior remaining unchanged. Tests must avoid leaking OpenSSL contexts, BIOs, buffers, file descriptors, libuv handles, or per-connection allocations on every failure path.

## Remaining limitations

- The contract fixes the certificate/key variable names, all-or-none enablement, plaintext default, host-system OpenSSL dependency, MQTT-only scope, and exclusions, but it does not prescribe a specific OpenSSL API layering or cipher/version policy. The coding role should choose the smallest ownership-safe API and record any material choice in the contract or a new ADR only if alternatives affect users or supported platforms.
- The contract says host build; the coding role must verify the actual host linker/library names available in this repository and document any inability to build the embedded target rather than weakening the requested TLS behavior.
- A live integration test may need a temporary certificate fixture and a separately launched server. Keep fixtures ephemeral and ensure the server is stopped and all listeners are drained after the test.

## Slice sizing

This remains one slice. Configuration, TCP transport, C shim, build linking, and HTTP-preservation tests are tightly coupled: splitting them would leave an unusable intermediate API or an untestable listener mode. The expected change is several modules and a few hundred lines, within one reviewable transport feature.
