# Tenant static assets

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Serving](#serving)
- [Paths and types](#paths-and-types)
- [Limits](#limits)
- [Admin API](#admin-api)
- [CLI](#cli)
- [From a function](#from-a-function)

</details>
<!-- docs-nav:end -->

Each tenant can store static files (stylesheets, scripts, images, fonts) that
the server serves publicly at `/static/<tenant>/<path>`. The design and its
trade-offs are in [ADR-0011](../adr/0011-static-assets-per-tenant.md).

## Serving

`GET /static/<tenant>/<path>` (and `HEAD`) needs no credentials.

| Header | Value |
| --- | --- |
| `Content-Type` | From the extension; text types add `; charset=utf-8` |
| `ETag` | The quoted SHA-256 of the body, in hex |
| `Cache-Control` | `public, max-age=300` |
| `X-Content-Type-Options` | `nosniff` |
| `Content-Security-Policy` | SVG only: `sandbox; default-src 'none'; img-src data:; style-src 'unsafe-inline'` |

A request whose `If-None-Match` lists the current ETag (or `*`) gets
`304 Not Modified`. An unknown tenant or path gets 404.

## Paths and types

- 1–16 segments separated by `/`, each 1–64 characters of `A-Z a-z 0-9 . _ -`.
- No segment starts with `.`. At most 255 bytes in all.
- The extension, case-insensitive, must be one of these:

| Extensions | Content-Type |
| --- | --- |
| `css` | `text/css` |
| `js`, `mjs` | `text/javascript` |
| `json`, `map` | `application/json` |
| `txt`, `csv` | `text/plain`, `text/csv` |
| `png`, `jpg`, `jpeg`, `gif`, `webp`, `avif`, `ico`, `svg` | The image type |
| `woff`, `woff2`, `ttf`, `otf` | The font type |
| `pdf`, `wasm`, `mp3`, `mp4`, `webm` | The matching type |

HTML is not accepted: pages come from functions, so they can use CSRF tokens,
identity and headers.

## Limits

| Limit | Value | Response when exceeded |
| --- | --- | --- |
| One file | 8 MiB | 413 `asset_too_large` |
| Files per tenant | 1000 | 413 `too_many_assets` |
| Bytes per tenant | 128 MiB | 413 `asset_quota_exceeded` |

Replacing a file counts its new size, not both sizes.

## Admin API

All three endpoints need admin credentials (Basic auth).

| Method and path | Body | Response |
| --- | --- | --- |
| `PUT /api/assets/<tenant>/<path>` | The raw file bytes | 201 when created, 200 when replaced or unchanged: `{tenant, path, contentType, size, sha256, result}`, where `result` is `created`, `replaced` or `unchanged` |
| `GET /api/assets/<tenant>` | | `{tenant, assets: [{path, contentType, size, sha256, updatedAtMs}], totalBytes}`, sorted by path |
| `DELETE /api/assets/<tenant>/<path>` | | 204, or 404 `asset_not_found` |

`PUT` creates the tenant if needed. It answers 400 `invalid_name` for a bad
tenant name and 400 `invalid_path` for a path or type that is not allowed.

## CLI

```sh
tagline-fn asset put <tenant> <file-or-directory> [--prefix <path>]
tagline-fn asset list <tenant>
tagline-fn asset delete <tenant> <path>
```

- `put` with a directory uploads every file under it. The asset path is the
  file's path relative to the directory.
- `put` with a single file uses the file's name.
- `--prefix v2` puts the files under `v2/`.
- Files whose SHA-256 matches the server's copy are not sent.
- Hidden files, and files the server refuses with 400 during a directory
  upload, are reported as skipped.
- The summary line counts uploaded, unchanged, skipped and failed files.
- The command exits 1 if any file failed.
- Server options are the same as for the other commands: `--url`, `--user`,
  `--password`, `TAGLINE_ADMIN_USER` and `TAGLINE_ADMIN_PASS`.

## From a function

`req.asset(path)` in [tagline:http](functions-http-router.md) builds the URL
for the invocation's tenant:

```js
import { html, page } from "tagline:html";

app.get("/", (req) => page(
  { title: "Board", styles: [req.asset("css/app.css")] },
  html`<img src="${req.asset("img/logo.svg")}" alt="">`,
));
```

Functions cannot upload or read assets.
