# Implementation slice: htmx-live-updates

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
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Remaining limitations](#remaining-limitations)
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Let a function mint a stream token for its own page with `streamToken()`,
and prove that htmx's SSE and WebSocket extensions swap HTML fragments
published through the stream hub.

## Requirement IDs

ADR-0010 Live updates, slice 5

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0010 Live updates — `streamToken(channels, { ttlSeconds, send })`, grant check, host-side signing | [ADR-0010 Live updates](../../../adr/0010-htmx-pages-from-functions.md#live-updates); token format, signing key and limits in [ADR-0009 Auth](../../../adr/0009-streams-sse-and-websocket-fan-out-from-functions.md); the existing token issuer behind `POST /api/stream-tokens/:tenant` in `src/app/http/impl/streams_handler.zig` and `src/app/streams`; the `tagline:events` host binding and the sandbox protocol in `functions/src/`. | `functions/src/` (`tagline:events` binding and the host call, including the isolated-process protocol); `src/app/streams` (reuse the issuer, do not duplicate signing); manifest grant checks; tests in both packages. | A function granted `stream:board` gets a token that subscribes to `/stream/<tenant>/board`; asking for `chat` without a grant fails with the existing permission error code; `*` is allowed only with a `stream:*` grant; `send: true` without a grant fails the same way; TTL above 24 h or below 1 s is rejected; the token is for the invoking tenant only and is refused on another tenant's stream; the call works in in-process and isolated-process execution; the signing key never appears in the sandbox protocol messages. | `make tagline-host-test TAGLINE_TEST_FILTER='stream token'` and `cd functions && zig build test --summary all`, then `make tagline-host-ci`. |
| ADR-0010 Live updates — SSE and WebSocket swaps of published HTML | ADR-0010; ADR-0009 SSE framing (`appendSseEvent` splits multi-line data into `data:` lines) and WebSocket frame shape; htmx `sse` and `ws` extension behaviour. | Tests in `src/app/streams` / `src/lib/http/stream.zig` as appropriate; a manual browser check recorded in the testing handoff. | A multi-line HTML fragment published as text arrives on SSE as consecutive `data:` lines that reassemble to the original; a `_gap` event is named `_gap` so `hx-trigger="sse:_gap"` can match; a WebSocket client message shaped like `ws-send` output (`{..., "HEADERS": {...}}`) reaches a `stream` trigger unchanged; a reply published to `@connectionId` reaches only that client. Manual: a page using `page({ htmx: { extensions: ["sse","ws"] } })` updates a list on publish and swaps an OOB element from a WebSocket reply. | Same commands; manual check recorded. |

## Scope

### Included

- `streamToken()` in `tagline:events` and its host implementation.
- Tests that pin the SSE/WebSocket shapes htmx depends on; fixes only if a
  test shows the hub breaks them.
- Streams reference update: publishing HTML, `sse-swap`, `_gap`,
  `htmx:sseError` reload, and setting `TAGLINE_STREAM_SECRET` for pages.

### Decisions made in coding

- `*` is refused: a `stream:*` publish grant is invalid at deploy, so no
  function could hold the grant it would need.
- A missing grant throws `code: "permission-denied"`; bad channels or
  lifetimes throw `RangeError`; without a token source (`tagline-fn run`),
  `code: "unavailable"`.
- The hub sends WebSocket events as `{"id","type","data"}` JSON, which
  htmx's ws extension would not swap. `tagline-ws-1.js`, our own small htmx
  extension served with htmx, hands the ws extension the `data` string and
  turns `_gap`/`_error` into `tagline:gap`/`tagline:error` events.
  `page({ htmx: { extensions: ["ws"] } })` loads it; pages use
  `hx-ext="ws, tagline-ws"`. The hub's frame format is unchanged.
- The app's source signs with the same `stream_signer` that checks
  subscriptions; signer errors map to `InvalidStreamToken`, never a crash.

### Excluded

- Changes to hub limits, replay or token format.
- Refreshing tokens without a page reload.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='stream token'`; `cd functions && zig build test --summary all`; then `make tagline-host-ci` | Passed: functions 76 + 8 (runtime and sandbox `streamToken` tests), host service and hub tests, host CI exit 0. |
| Manual browser | always | Live list and WebSocket OOB swap observed on a local server | Server-level check passed with curl: a deployed function's page carries a minted token, the SSE subscription with it receives the escaped `<li>` posted through the page's form, a bad token and another channel get 401. Not yet observed in a browser. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass` (browser check pending)

## Failure, restart, and resource cases

- Without `TAGLINE_STREAM_SECRET`, tokens minted before a restart are
  refused afterwards; the test documents the 401 so the reference advice is
  grounded.
- A token request that fails the grant check returns an error to JavaScript
  and issues nothing; there is no partial token.
- The host call is bounded like other host calls and allocates only the
  token string, freed after it is copied into the JS runtime.

## Remaining limitations

- Tokens cannot be revoked (ADR-0009); a page token is valid until it
  expires.

## Slice sizing

One slice: the token call is what makes the hub usable from a page, and the
shape tests are small. It depends on `htmx-module` only for the manual page;
it can proceed in parallel with `htmx-csrf`.
