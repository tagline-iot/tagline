# Implementation slice: htmx-assets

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

Serve pinned htmx 2 and its `sse` and `ws` extensions from the server binary at
`GET /_tagline/htmx/<version>/<file>`, so function pages load htmx without a
CDN or a function invocation.

## Requirement IDs

ADR-0010 Assets, slice 1

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0010 Assets — embedded, versioned, cacheable htmx files on a public route that does not collide with the SPA | [ADR-0010 Assets](../../../adr/0010-htmx-pages-from-functions.md#assets); the existing embedded page pattern in `src/app/http/impl/streams_handler.zig` (`@embedFile` of `assets/stream_dashboard.html`); route order in `src/app/http/routes.zig` (the SPA fallback `/*` is last). `functions/src/js/vendor/htmx/` (files, licences, `README.md` with package versions, integrity and SHA-256 checksums) and `functions/src/htmx_assets.zig` (embeds them, owns `version`, exported as `functions.htmx_assets` so `tagline:html` and the server share one version); a new `src/app/http/impl/htmx_assets_handler.zig`; `src/app/http/routes.zig`; `src/app/http/api_metadata.zig`; `src/test_root.zig`. | Handler tests: each file is served with `text/javascript; charset=utf-8`, `Cache-Control: public, max-age=31536000, immutable` and a strong ETag; `If-None-Match` with that ETag (also in a list, weak, or `*`) answers 304 with no body; unknown version, unknown file and `..` segments answer 404 without caching headers; the route needs no credentials when admin auth is configured; `/assets/...` still reaches the frontend handler. | `make tagline-host-test TAGLINE_TEST_FILTER='htmx assets'` passes, then `make tagline-host-ci`; `curl -i /_tagline/htmx/<version>/htmx.min.js` on a running server shows the headers above. |

## Scope

### Included

- Vendor the minified htmx 2 release and the `htmx-ext-sse` and
  `htmx-ext-ws` builds that match it, with their licences and a README that
  records versions, upstream URLs and SHA-256 checksums.
- A static table of `(version, file) → embedded bytes, ETag`. The ETag is
  `"htmx-<version>-<file>"`: bytes never change within a version (the
  README checksum test enforces that the README is updated with them), and
  hashing 50 KB at comptime is not worth the compile time.
- One public `GET` route under `/_tagline/htmx/`, registered before the SPA
  fallback, plus `HEAD` if the router supports it for other static routes.
- OpenAPI metadata so the route appears in `/docs`.
- Keep the pinned version in `functions/src/htmx_assets.zig`, the package
  that also owns `tagline:html`, so the next slice can check that `page()`
  uses the same version.

### Excluded

- Changes to `tagline:html` or any JavaScript module (slice 2).
- Compression, range requests, or a general static-file server.
- Tenant-provided assets.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='htmx assets'`; `cd functions && zig build test`; then `make tagline-host-ci` | Passed: 6/6 focused host tests, functions 70 + 8, host CI exit 0. Live server: 200 with headers and matching SHA-256, 304 on ETag, 404 for unknown version, no credentials needed with admin auth on, route listed in `/openapi.json`. |
| Documentation | always | `dokku check --format json` | Not run. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- Embedded bytes are static; the response borrows them (`owns_body` is
  false), so the handler allocates nothing.
- A malformed `If-None-Match` header is ignored, not an error.
- The checksums in the vendor README match the embedded files (a test reads
  them through the same embed and compares).

## Remaining limitations

- Vendored: `htmx.org@2.0.11`, `htmx-ext-sse@2.2.4`, `htmx-ext-ws@2.0.4`
  (npm integrity verified at download), all 0BSD.
- The ADR does not require gzip; the minified file is served as is.

## Slice sizing

One small, reviewable slice: files, one handler, one route. Everything else
in ADR-0010 depends on the path existing, so it goes first.
