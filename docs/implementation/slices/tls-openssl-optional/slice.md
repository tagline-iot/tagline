# Implementation slice: tls-openssl-optional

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

Enable TLS only when OpenSSL exists: builds without OpenSSL must retain the
plaintext MQTT/HTTP functionality, while a TLS configuration must never be
silently downgraded to plaintext.

## Requirement IDs

TLS-OPENSSL-OPTIONAL-1

## Scope and source of truth

The direct source of truth is the user request, interpreted together with the
existing MQTT TLS contract's OpenSSL risk clause: when OpenSSL cannot be linked,
the build may remain plaintext-capable, but a requested TLS listener must fail
explicitly rather than silently serving plaintext. The implementation must
preserve the repository's lib/application boundary and the existing MQTT TLS
contract for certificate/key configuration.

| Requirement | Source of truth | Owning package or module and source paths | Tests to add or change | Observable acceptance gate |
| --- | --- | --- | --- | --- |
| TLS-OPENSSL-OPTIONAL-1 | User request: “enable TLS only when OpenSSL exists”; [MQTT native TLS contract](../../../plans/mqtt-native-tls-contract.md), Goal/Scope/Risks/Done when: OpenSSL is the TLS dependency, plaintext is the default with no TLS paths, and unavailable OpenSSL must not cause a requested TLS configuration to downgrade silently. | Build feature detection and conditional native dependency wiring in `build.zig`; OpenSSL-gated C transport implementation and API in `src/cshim/lw_uv.c` and `src/cshim/lw_uv.h`; transport selection in `src/lib/uv.zig` and `src/lib/tcp/tcp.zig`; TLS configuration/startup error propagation in `src/app/config.zig` and `src/app/server.zig`; contract wording in `docs/plans/mqtt-native-tls-contract.md` if the supported-build behavior changes. | Add focused build/transport coverage for an OpenSSL-enabled build and a deterministic OpenSSL-disabled build or feature configuration. Verify plaintext listener startup and existing HTTP behavior with OpenSSL disabled; verify TLS listener setup/handshake when enabled; verify configured certificate/key paths return a clear unavailable-feature/startup error when TLS is disabled. Keep existing config all-or-none tests and live TLS integration coverage. | A build/test invocation that intentionally disables or removes OpenSSL compiles and runs the plaintext path without OpenSSL symbols or headers; the normal host build detects/uses OpenSSL and passes the TLS integration; TLS requested without the capability fails before listener startup; `make tagline-host-ci` and `dokku check --format json` pass. |

## Scope

### Included

- Detecting whether the target/build has usable OpenSSL headers and libraries,
  and expressing that result as a compile-time transport capability.
- Compiling/linking OpenSSL code only for the enabled capability; ensuring the
  no-OpenSSL build does not include OpenSSL headers, symbols, or unconditional
  `ssl`/`crypto` linker requirements.
- Preserving the existing plaintext MQTT path and HTTP behavior when OpenSSL
  is unavailable.
- Returning an explicit configuration/startup error when certificate and key
  paths request TLS but the OpenSSL capability is unavailable. Do not silently
  fall back to plaintext in that case.
- Focused tests and a deterministic build/test mode that exercises both
  OpenSSL-present and OpenSSL-absent behavior without modifying the host's
  installed libraries.
- Updating the MQTT TLS contract's supported-build wording if needed to make
  the optional dependency and explicit-failure behavior durable documentation.

### Excluded

- Reimplementing the OpenSSL handshake, encrypted buffering, or certificate
  handling already delivered by the `mqtt-native-tls` slice.
- MQTT protocol parsing, authentication, HTTP TLS, or changes to HTTP routes.
- Installing, vendoring, downloading, or packaging OpenSSL for any target.
- Silently switching a TLS-configured listener to plaintext, weakening
  certificate/key all-or-none validation, or changing the default MQTT port.
- Cross-target OpenSSL packaging policy beyond recording the build capability
  and explicit failure behavior needed by this slice.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under `ui/` | `cd ui && npm test` | Does not apply: this slice changes no UI files. |
| Focused behavior | always | Normal host: `make tagline-host-test TAGLINE_TEST_FILTER='TLS'`; full host: `make tagline-host-ci`; live integration: `tests/mqtt_tls_integration.sh`; OpenSSL-disabled build/test command established by the coding role and recorded here | Pass: normal and `-Dopenssl=false` focused suites, full host CI, enabled TLS/plaintext/HTTP integration, disabled executable build, and static no-OpenSSL linkage checks passed. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Must return zero errors/issues. |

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

The implementation and tests must cover: OpenSSL headers present but libraries
unavailable; libraries present but headers unavailable; an explicitly disabled
OpenSSL capability; normal OpenSSL-enabled TLS startup; no TLS paths with and
without OpenSSL; certificate/key configured while OpenSSL is unavailable;
one-sided certificate/key configuration; missing or invalid certificate/key
files; normal plaintext listener startup; and HTTP startup/request behavior in
the no-OpenSSL build. Repeated build/test runs must not leave generated feature
files, temporary certificates, processes, listener sockets, or build-cache
artifacts outside the repository's normal ignored directories. Any transport
or listener allocation that fails after capability selection must release its
allocated handles and configuration-owned paths.

## Remaining limitations

- The user request does not prescribe how availability is detected. The coding
  role should choose a deterministic Zig build mechanism compatible with this
  repository's Zig version and both host and target builds; do not rely only on
  a developer-specific Homebrew path or an accidental linker failure.
- The user request does not name the exact error type/message for “TLS
  requested but OpenSSL unavailable.” Define a stable, testable application or
  transport error consistent with existing startup error propagation and record
  it in the handoff.
- The current environment appears to have OpenSSL available, so the absent-
  OpenSSL path must be simulated by an explicit build feature or isolated
  toolchain check rather than inferred from the normal host run.
- Do not claim cross-compilation support merely because the no-OpenSSL host
  mode works. Record any target-specific limitations and keep the contract's
  no-silent-downgrade rule.

## Slice sizing

This remains one slice. Build detection, conditional C compilation/linking,
transport capability reporting, startup error behavior, and dual-mode tests are
tightly coupled; splitting them would leave either an unbuildable intermediate
state or an untested fallback policy. The expected change is a few modules and
focused tests, within one reviewable transport/build adjustment.
