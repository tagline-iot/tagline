# Implementation slice: htmx-module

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

Add the built-in `tagline:htmx` module: the `htmx()` router middleware with
`req.htmx` and `res.hx`, htmx-aware redirects and error fragments, and
`render()` for full page or fragment; add `req.prefix` and `req.url()` to
`tagline:http`.

## Requirement IDs

ADR-0010 tagline:htmx, slice 3

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0010 tagline:htmx — request fields, response headers, redirects, errors, `render`, `Vary` | [ADR-0010 tagline:htmx](../../../adr/0010-htmx-pages-from-functions.md#taglinehtmx); htmx 2 request and response header reference (recorded by coding); `Router`, `Response.redirect` and error mapping in `functions/src/js/http.js`; `builtin_modules` in `functions/build.zig`. | New `functions/src/js/htmx.js`; `functions/build.zig` (`builtin_modules`); `functions/src/js/http.js`; runtime tests; `docs/adr/0006-functions-runtime-lambda-style-handlers-on-quickjs-and-sqlite.md` module table. | Driving a router through `handler()` with synthetic events: `req.htmx` reflects `HX-Request`, `HX-Boosted`, `HX-History-Restore-Request`, `HX-Target`, `HX-Trigger`, `HX-Trigger-Name`, `HX-Current-URL`, `HX-Prompt` (header names case-insensitive); `res.hx.trigger` merges several calls into one JSON header and picks `HX-Trigger-After-Settle`/`-Swap`; `res.redirect` on an htmx request gives 200 + `HX-Location` (same origin) or `HX-Redirect` (other origin) and a 3xx otherwise; a thrown `HttpError(404)` on an htmx request gives status 404, a fragment, `HX-Retarget: #errors`, `HX-Reswap: innerHTML`; a 422 keeps the original target; `renderError` and `errorTarget` options apply; `render` returns fragment vs. page for plain, boosted and history-restore requests and always sets `Vary: HX-Request`; `req.url("/x")` under `/fn/acme/todos` mounted at `/admin` is `/fn/acme/todos/admin/x`. | `cd functions && zig build test --summary all`, then `make tagline-host-ci`; a deployed example answers `curl -H 'HX-Request: true'` with a fragment and without the header with a page. |

## Scope

### Included

- `functions/src/js/htmx.js` exporting `htmx(options)`, `render`, `isHtmx`
  and the error renderer default; registered as `tagline:htmx` and compiled
  to bytecode.
- `req.prefix` derived from `event.rawPath` minus `event.path` (empty for
  non-request events) and `req.url(path)` in `tagline:http`.
- The redirect rewrite implemented inside the middleware (wrapping
  `res.redirect` for that request only), not as a change to plain requests.
- Error handling as router error middleware so existing `HttpError` mapping
  and headers (for example `WWW-Authenticate`) are kept.
- A short section in the http router reference for `req.prefix`/`req.url()`.

### Excluded

- CSRF (`htmx-csrf`), stream tokens (`htmx-live-updates`), the
  `functions-htmx` reference page and example (`htmx-example-docs`).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test --summary all`; then `make tagline-host-ci` | Not run. |
| Documentation | always | `dokku check --format json` | Not run. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`

## Failure, restart, and resource cases

- Header values set through `res.hx` that contain CR or LF are rejected
  with `TypeError`, so a user value cannot split headers.
- `HX-Current-URL` and `HX-Prompt` are untrusted input; they are exposed as
  strings and never used to build redirects by the middleware.
- Same-origin detection for redirects treats relative URLs as same origin
  and compares scheme, host and port of absolute ones with `Host`.
- Import cost of `tagline:htmx` is measured in a release build and stays
  under 1 ms per invocation; record the number in the coding handoff.

## Remaining limitations

- `render` chooses only between two values the handler supplies; partial
  templates and layouts are the developer's own functions.
- The default error fragment shows the `HttpError` message; 5xx messages are
  replaced by a generic text so internal errors do not leak.

## Slice sizing

One slice: the middleware's request, response, redirect and error behaviour
share one object model and one test harness. `req.url()` is included because
every fragment in the tests needs it.
