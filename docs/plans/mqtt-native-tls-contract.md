# MQTT native TLS contract

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Goal](#goal)
- [Scope](#scope)
- [Phases](#phases)
- [Slices](#slices)
- [Risks](#risks)
- [Done when](#done-when)

</details>
<!-- docs-nav:end -->

**Status:** complete  
**Updated:** 2026-11-06  

## Goal

The MQTT TCP listener supports native OpenSSL TLS termination without changing
HTTP behavior. TLS is enabled only when both certificate and private-key paths
are configured.

## Scope

In scope:

- `TAGLINE_TLS_CERT` identifies the server certificate PEM file.
- `TAGLINE_TLS_KEY` identifies the server private-key PEM file.
- Both variables are required together; only one is a startup configuration
  error.
- With neither variable set, MQTT remains plaintext on the configured default
  port 1883.
- With both set, MQTT performs native TLS termination before invoking the MQTT
  handler.
- OpenSSL is an optional system TLS dependency. Builds detect it through
  `pkg-config` by default and accept `-Dopenssl=false` for deterministic
  plaintext-only builds.
- When OpenSSL is unavailable, plaintext MQTT and HTTP remain available, but a
  configured certificate/key pair fails startup explicitly; it is never
  silently downgraded to plaintext.
- HTTP remains unchanged and does not use these TLS settings.

Out of scope:

- HTTP TLS termination.
- MQTT protocol parsing or authentication changes.
- Client-certificate authentication and certificate renewal.

## Phases

State is one of planned, in progress, done, blocked, or deferred.

| Phase | State | Notes |
| --- | --- | --- |
| MQTT native TLS | complete | Native MQTT TLS, configuration validation, host build linkage, and HTTP regression checks are implemented and verified. |

## Slices

Bounded pieces of work for one agent session each. Add one with
`dokku scaffold slice <id> --objective "..."`; the queue file is `docs/plans/SLICES.md`.

## Risks

The existing libuv shim exposes plaintext byte callbacks, so TLS requires
OpenSSL handshake and encrypted read/write buffering in the shared TCP shim.
If system OpenSSL cannot be linked on a target, the host-only build constraint
must be documented rather than silently serving plaintext when TLS is requested.

## Done when

Checks that are concrete and can be run or observed.

- `make tagline-host-ci` passes.
- A TLS client can complete a handshake against MQTT when both variables are
  set.
- Plain MQTT continues to work when neither variable is set.
- HTTP tests and listener defaults remain unchanged.
- A one-sided certificate/key configuration fails before listeners start.
- `dokku check` passes.
