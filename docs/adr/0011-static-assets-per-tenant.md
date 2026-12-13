# ADR-0011: Static assets per tenant

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-13  
## Context

Function pages (ADR-0010) need stylesheets, scripts, images and fonts. A
function can answer them, but each one costs an invocation on a small pool
(ADR-0006, ADR-0007), and responses are capped at the function's result
size. A CDN is not an option on LAN-only deployments, which are the reason
the server serves htmx itself. ADR-0010 left "a tenant asset store" to a
separate decision; this is it.

Forces:

- Assets are small, change on deploys, and are read far more often than
  written. Browsers cache them well with ETags.
- Each tenant has its own SQLite store, but that store belongs to the
  function workers' threads. The control database already holds what
  deploys write: functions, workers, secrets.
- The API, the admin SPA, function pages and the assets share one origin.
  Admin credentials are Basic auth, which browsers attach to every request
  to the origin. A tenant's HTML or SVG opened at that origin could run
  script against the API.
- The HTTP transport reads a request of up to 64 MiB into memory.

## Decision

We will store tenant assets in the control database and serve them publicly
from the server, without invoking functions.

- **Storage.** A `tenant_assets` table in the control database: tenant,
  path, content type, SHA-256, size, the bytes, and times. One row per
  file; a repository under `src/app/repository/impl` owns the SQL.
- **Serving.** `GET /static/:tenant/<path>` is public. Responses carry:
  - `Content-Type` from the path's extension, and
    `X-Content-Type-Options: nosniff`;
  - `ETag` (the SHA-256) and `Cache-Control: public, max-age=300`; a
    matching `If-None-Match` answers 304;
  - for SVG, `Content-Security-Policy: sandbox; default-src 'none';
    img-src data:; style-src 'unsafe-inline'`, so an SVG opened directly
    runs no script.
- **Types.** The extension decides the type, from a fixed list: `css`,
  `js`, `mjs`, `json`, `map`, `txt`, `csv`, `png`, `jpg`, `jpeg`, `gif`,
  `webp`, `avif`, `ico`, `svg`, `woff`, `woff2`, `ttf`, `otf`, `pdf`,
  `wasm`, `mp3`, `mp4`, `webm`. HTML is not on it: pages come from
  functions, where `tagline:html` escapes what they show. Other files are
  refused at upload.
- **Paths.** 1-16 segments of 1-64 `A-Z a-z 0-9 . _ -`, not starting with
  `.`, at most 255 bytes, ending in an allowed extension.
- **Upload.** Admin-only:
  - `PUT /api/assets/:tenant/<path>` with the bytes as the body creates or
    replaces a file (and the tenant, if new);
  - `GET /api/assets/:tenant` lists paths, types, sizes and hashes;
  - `DELETE /api/assets/:tenant/<path>`.

  `tagline-fn asset put <tenant> <file-or-directory> [--prefix <path>]`
  uploads a file or a directory tree, skipping unchanged files by hash;
  `asset list` and `asset delete` mirror the API.
- **Limits.** 8 MiB per file; 1000 files and 128 MiB per tenant. Exceeding
  them is a 413 with the limit named.
- **Functions.** `req.asset("css/app.css")` in `tagline:http` is
  `/static/<tenant>/css/app.css`, for `page({ styles: [...] })`.

Out of scope:

- Uploading from functions, and reading assets in functions.
- HTML, directory listings and index files: this is not a static site
  host.
- Content-hashed URLs with immutable caching, compression and range
  requests. ETags keep revalidation cheap until these are needed.
- A separate origin for tenant content.

## Consequences

- A tenant's page loads its CSS, scripts and images without invocations,
  on LAN-only deployments too, and a browser revalidates them with a 304.
- Assets are backed up and migrated with the control database. They also
  grow it: the per-tenant limits bound that, and a server with many tenants
  should watch its size.
- Serving reads the row on the event loop thread, like the other control
  database endpoints. Files of a few MiB make that a short block; the 8 MiB
  limit bounds it. Revisit with a cache or files on disk if it shows.
- JavaScript assets run with the page's origin, like any script a tenant's
  page includes today; only admins upload them.
- With `max-age=300`, a changed file reaches browsers within five minutes,
  or at once for those that revalidate. Name files with a version when a
  change must show immediately.
- Revisit when tenants need HTML, larger files, or a separate origin.
- The API, limits and CLI are listed in
  [Tenant static assets](../reference/tenant-static-assets.md).
