# Implementation slice: htmx-csrf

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

Protect form and htmx posts with `csrf({ secret })` in `tagline:htmx`: an
Origin/`Sec-Fetch-Site` check plus a signed double-submit token, carried
automatically by `page({ csrf })` and `csrfField()`.

## Requirement IDs

ADR-0010 CSRF, slice 4

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0010 CSRF — origin check, HMAC token bound to a cookie, token transport in header or form field, page integration | [ADR-0010 CSRF](../../../adr/0010-htmx-pages-from-functions.md#csrf); `tagline:crypto` (HMAC-SHA256, random bytes, constant-time compare) and `tagline:secrets` from [functions-crypto-and-secrets](../../../reference/functions-crypto-and-secrets.md); cookie helpers in `functions/src/js/http.js`. | `functions/src/js/htmx.js`; `functions/src/js/html.js` (`page({ csrf })`); runtime tests; `docs/reference/functions-crypto-and-secrets.md` cross-link. | GET/HEAD/OPTIONS pass and receive a `__Host-csrf` cookie (`Secure`, `HttpOnly`, `SameSite=Lax`, `Path=/`) when missing, falling back to a non-`__Host-` name when the request is not HTTPS; POST/PUT/PATCH/DELETE without token → 403; wrong signature, token for another cookie, or token from another secret → 403; `Sec-Fetch-Site: cross-site` → 403 even with a valid token; no `Sec-Fetch-Site` and `Origin` ≠ `Host` → 403; valid token in `X-CSRF-Token` or `_csrf` form field → passes; `csrf()` with a missing secret throws when the app is built; `page({ csrf: token })` puts escaped `hx-headers` JSON on `<body>`; `csrfField(req)` renders a hidden input. | `cd functions && zig build test --summary all`, then `make tagline-host-ci`. |

## Scope

### Included

- `csrf({ secret, cookie, header, field })` middleware with the defaults in
  the ADR, exposing `req.csrfToken`.
- Constant-time comparison of signatures.
- `page({ csrf })` and `csrfField(req)`.
- A reference section explaining setup: create the secret with
  `tagline-fn secret`, grant `secrets`, add `csrf()` before routes.

### Decisions made in coding

- `secret` is a string, a promise, or a function returning either, because
  `tagline:secrets` is asynchronous: `secret: () => secrets.require("csrf-key")`.
  `csrf()` without `secret` throws when the app is built; a missing secret
  value fails the request with 500 and never skips the check.
- The cookie is `tagline-csrf`, and `__Host-tagline-csrf` with `Secure` when
  `X-Forwarded-Proto` is `https`, both with `Path=/`. One cookie serves all
  functions on the origin; each derives its own token with its own secret.
- Requests with neither `Sec-Fetch-Site` nor `Origin` (non-browser clients)
  pass the origin check and still need the token. `Sec-Fetch-Site:
  same-site` is refused.
- A refused htmx request gets the `htmx()` error fragment in `#errors`.

### Excluded

- Sessions, login, or binding the token to a user identity.
- Token rotation per request; one token per CSRF cookie is enough.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test --summary all`; then `make tagline-host-ci` | Passed: functions 74 + 8 with the new CSRF runtime test; host CI exit 0. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- A malformed cookie or token (wrong length, bad base64url) is a 403, not a
  500.
- Rotating the secret invalidates all tokens; open pages get 403 until
  reloaded. Document this.
- The check runs before the body is used by any handler; a rejected request
  never reaches application code.

## Remaining limitations

- Same-origin is judged against the `Host` header the function sees; behind
  a proxy that rewrites `Host`, the `Sec-Fetch-Site` check is what protects
  modern browsers. Record the proxy assumption in the reference page.

## Slice sizing

One slice: middleware, token format and page integration must change
together or the token cannot reach the check.
