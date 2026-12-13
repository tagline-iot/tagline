# ADR-0010: htmx pages from functions

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-13  
## Context

Functions can already serve web pages. The `tagline:http` router answers
requests at `/fn/:tenant/:name/<path>`. `tagline:html` builds escaped
markup, and `tagline:mustache` and `tagline:marked` render templates and
Markdown. Forms post `application/x-www-form-urlencoded` bodies, which
reach handlers as `req.body`. Streams (ADR-0009) push events to browsers
over SSE and WebSocket.

What is missing is interactivity without a JavaScript build. Today a tenant
who wants a button that updates part of a page writes their own client
script. htmx fits the platform: the server answers with HTML fragments,
which `tagline:html` already produces, and htmx swaps them into the page.
Its SSE and WebSocket extensions can consume the streams the hub already
serves.

These facts and constraints shape the decision:

- **A function invocation is expensive compared with a static file.**
  Invocations run on a small pool (ADR-0006, ADR-0007). Serving `htmx.js`
  from a function would cost one invocation per page view that misses the
  browser cache.
- **Some deployments have no internet access.** Gateways and on-premises
  LoRa servers often run on isolated networks. A page that loads htmx from a
  public CDN breaks there, and a CDN is also a third-party origin to trust.
- **`/assets/` is taken.** The SPA frontend is served from `/*` (Vite emits
  its bundle under `/assets/`), so built-in files need a different prefix.
- **Function pages live under a prefix.** A function mounted at
  `/fn/acme/todos` sees `req.path` = `/items`. The event's `rawPath` has the
  full path, but the router does not expose the prefix, so absolute links in
  a fragment are easy to get wrong.
- **htmx changes the escaping model.** htmx acts on `hx-*` attributes in
  every fragment it swaps in, so some attributes behave like code:
  - `hx-get` and `hx-post` are URLs.
  - `hx-on*`, `js:` values in `hx-vals`, and `[...]` filters in `hx-trigger`
    are evaluated as JavaScript.

  `tagline:html` escapes text, which stops users from creating attributes.
  It does not yet stop a developer from interpolating a user value into one
  of these.
- **htmx requests differ from page loads.**
  - htmx follows a 3xx redirect inside its XHR and swaps the whole target
    page into the target element.
  - htmx 2 does not swap 4xx and 5xx responses by default.
  - The same URL answers a full page or a fragment depending on
    `HX-Request`, so caches need `Vary: HX-Request`.
- **Form posts with cookie sessions need CSRF protection.** Nothing in the
  router provides it.
- **The browser cannot mint stream tokens.** Stream subscriptions need a
  stream token or admin credentials. Tokens are issued only by the admin API
  and the CLI, so a function cannot hand its own page a token.

## Decision

We will support htmx as the way to build interactive pages from functions.
The server serves htmx itself, the libraries render htmx-aware responses,
and streams carry HTML fragments.

```mermaid
flowchart LR
    B[browser + htmx] -- "GET /_tagline/htmx/..." --> S[server, embedded files]
    B -- "hx-get / hx-post<br/>HX-Request: true" --> F[function<br/>tagline:http + tagline:htmx]
    F -- "full page or fragment" --> B
    F -- "publish('stream:board', 'card', html)" --> H[stream hub]
    H -- "SSE: sse-swap / WS: OOB swap" --> B
```

### Assets

- The server embeds pinned releases of htmx 2 and its `sse` and `ws`
  extensions. It serves them at `GET /_tagline/htmx/<version>/<file>`.
  - Responses carry `Cache-Control: public, max-age=31536000, immutable`
    and an ETag.
  - The route is public and needs no tenant.
  - Licences and the pinned versions live beside the files.
- **Upgrades.** Upgrading htmx adds a new version path. The path that
  `page()` emits changes with it.

### Page shell

- `page({ htmx: true })` in `tagline:html`:
  - adds the htmx script tag;
  - adds an `htmx-config` meta element;
  - adds an empty `<div id="errors" role="alert">` for error fragments.
- `page({ htmx: { extensions: ["sse", "ws"] } })` also adds those extension
  scripts.
- The config meta element sets:
  - `selfRequestsOnly: true`;
  - `historyCacheSize: 0`, so pages holding private data are not copied
    into `localStorage`;
  - `responseHandling`: 204 swaps nothing, 2xx swaps, and 4xx and 5xx swap
    as errors, so error fragments render.
- `page({ htmxConfig })` overrides these keys.

### Escaping

`tagline:html` treats htmx attributes by what they do.

| Attribute | Rule for interpolated values |
| --- | --- |
| `hx-get`, `hx-post`, `hx-put`, `hx-patch`, `hx-delete`, `hx-push-url`, `hx-replace-url`, `sse-connect`, `ws-connect` | URL attributes: the value goes through `safeUrl`. `true` and `false` stay allowed for the push and replace attributes. |
| `hx-on*`, `hx-vals`, `hx-vars`, `hx-headers`, `hx-trigger` | Code: interpolating a value that is not `SafeHtml` throws a `TypeError`. |
| All other `hx-*` attributes (`hx-target`, `hx-swap`, ...) | Ordinary attributes: escaped as before. |

- A new `hx(options)` helper builds these attributes safely:
  - `hx({ post: req.url("/items"), target: "#list", swap: "beforeend", vals: { id } })`
    produces `hx-*` attributes.
  - `vals` and `headers` are JSON-encoded. A JSON object never starts with
    `js:`.
  - Its `trigger` accepts the documented trigger keywords only, with no `[`
    filter.
- `attrs()` applies the same rules.

### `tagline:htmx`

`tagline:htmx` is a new built-in module, compiled to bytecode like the
others. Its `htmx()` router middleware adds the following.

- **Reading the request.** `req.htmx` holds:
  - `request`, `boosted` and `historyRestore`;
  - `target`, `trigger`, `triggerName` and `currentUrl`;
  - `prompt`.

  On a request that did not come from htmx, `req.htmx.request` is false.
- **Response headers.** `res.hx` sets them:
  - `trigger(name | {name: detail}, {after: "settle" | "swap"})`;
  - `pushUrl`, `replaceUrl` and `refresh()`;
  - `location(path | spec)` and `redirect(url)`;
  - `retarget`, `reswap` and `reselect`.
- **Redirects.** On an htmx request, `res.redirect(url)` answers 200 with
  `HX-Location` for same-origin URLs and `HX-Redirect` for others. Plain
  requests still get a 3xx.
- **Errors.** When a handler throws on an htmx request:
  - the response is the error rendered as a fragment, by the default
    renderer or `htmx({ renderError })`;
  - the status code is kept;
  - `HX-Retarget` is set to `htmx({ errorTarget })` (default `#errors`) and
    `HX-Reswap` to `innerHTML`;
  - a 422 is not retargeted, so a form can re-render itself with validation
    messages.
- **Full page or fragment.** `render(req, res, { page, fragment })` sends the
  fragment to htmx requests that are not boosted and not history restores.
  It sends the full page otherwise, and always sets `Vary: HX-Request`.

`tagline:http` gains `req.prefix` (the mount path, which is `rawPath`
without `path`) and `req.url(path)` (`prefix + baseUrl + path`). Fragments
can then build correct absolute URLs wherever the function is mounted.

### CSRF

- `csrf({ secret })` in `tagline:htmx` protects unsafe methods (anything
  other than GET, HEAD and OPTIONS).
- It rejects a request with 403 when either check fails:
  - **Origin.** `Sec-Fetch-Site` must be `same-origin`, or, when that header
    is absent, `Origin` must match `Host`.
  - **Token.** The request must carry a signed token in `X-CSRF-Token` or a
    `_csrf` form field.
- The token:
  - is an HMAC-SHA256 over a random value bound to a cookie (`tagline:crypto`
    with a key from `tagline:secrets`);
  - is exposed as `req.csrfToken`.
- `page({ csrf: req.csrfToken })` writes
  `hx-headers='{"X-CSRF-Token": ...}'` on `<body>`, so every htmx request
  carries the token. `csrfField(req)` renders the hidden input for plain
  forms.

### Live updates

- **Minting tokens.** `streamToken(channels, { ttlSeconds, send })` in
  `tagline:events` asks the host for a stream token.
  - Each channel must be covered by one of the function's
    `stream:<channel>` publish grants. `*` is refused, since no function
    can hold a `stream:*` grant.
  - The host signs the token with the hub key, which never enters
    JavaScript. The lifetime limits of ADR-0009 apply.
- **SSE.**
  - A page subscribes with
    `hx-ext="sse" sse-connect="/stream/<tenant>/<channel>?token=..."`.
  - A function pushes markup with
    `publish("stream:<channel>", "<type>", String(fragment))`.
  - `sse-swap="<type>"` swaps it in.
  - Elements with `hx-trigger="sse:_gap"` reload when the hub reports lost
    events.
- **WebSocket.**
  - The hub sends `{"id","type","data"}` frames, which the `ws` extension
    would not swap. A small extension of ours, `tagline-ws`, served with
    htmx, unwraps them: it hands over `data` when it is text and turns
    `_gap` and `_error` into `tagline:gap` and `tagline:error` events.
  - A page connects with `hx-ext="ws, tagline-ws" ws-connect=...`, using a
    `send` token.
  - `ws-send` forms arrive at the function's `stream` trigger as JSON
    messages: the form values plus a `HEADERS` object.
  - The function answers that client with
    `publish("stream:<channel>@<connectionId>", ...)`. The answer contains
    elements with ids, which the extension swaps out of band.

Out of scope:

- **Login, sessions and user accounts for page visitors.** Tenants build
  these with cookies, `tagline:crypto` and their own documents. The CSRF
  cookie is not a session.
- **Server-side components or a template language beyond `tagline:html`,
  `tagline:mustache` and `tagline:marked`.**
- **Serving tenant static files** (images, stylesheets) from the server.
  Functions may still answer them; a tenant asset store is a separate
  decision.
- **A Content-Security-Policy set by the platform.** htmx's defaults rely on
  `eval` for `hx-on` and trigger filters, so a strict CSP would break them.
  Tenants who want one set it with `res.set` and avoid those features.
- **htmx 1.x, Alpine, hyperscript and other client libraries.**

### Implementation slices

Listed in [SLICES.md](../implementation/SLICES.md#htmx-pages-adr-0010),
in dependency order:

1. [htmx-assets](../implementation/slices/htmx-assets/slice.md)
2. [htmx-html-safety](../implementation/slices/htmx-html-safety/slice.md)
3. [htmx-module](../implementation/slices/htmx-module/slice.md)
4. [htmx-csrf](../implementation/slices/htmx-csrf/slice.md)
5. [htmx-live-updates](../implementation/slices/htmx-live-updates/slice.md)
6. [htmx-example-docs](../implementation/slices/htmx-example-docs/slice.md)

## Consequences

- **Pages without a build step.** A tenant can build an interactive page,
  such as forms, inline edits, infinite lists and live boards, as one
  function plus the htmx file the server already serves. That page works
  offline and on LAN-only deployments.
- **Live boards from existing pieces.** Any trigger that already publishes
  to a stream can update a page by publishing HTML instead of JSON. The 64
  KiB event limit of ADR-0009 also limits a pushed fragment's size.
- **htmx attributes are guarded like `href`.** The `TypeError` on
  interpolated `hx-on` and `hx-vals` values is a breaking change for any
  template that did that already. None exist in the repository; the html
  reference page must say why.
- **The pinned htmx version must be maintained.** Security fixes mean
  re-vendoring and a server release. Old version paths stay served, so
  cached pages keep working across upgrades.
- **Stream tokens expire.** A token embedded in a page expires (at most 24
  h) and becomes invalid on restart unless `TAGLINE_STREAM_SECRET` is set.
  The SSE extension then retries and fails with 401. Pages that stay open
  for long should reload on `htmx:sseError`. The streams reference must
  recommend setting the secret for htmx pages.
- **The CSRF check needs a secret.** A tenant using `csrf()` must create a
  secret and grant the function `secrets`. Without it, `csrf()` throws at
  startup, rather than silently skipping the check.
- **Errors swap into the page.** Because 4xx and 5xx responses swap by
  default config, error fragments need a place to go; the default page
  shell provides `#errors`. Pages built without `page()` must add one.
- **Revisit:**
  - when htmx ships a major version;
  - when tenants need static assets served without invocations;
  - when per-visitor sessions become a platform concern rather than tenant
    code.
