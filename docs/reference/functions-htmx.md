# tagline:htmx

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [htmx()](#htmx)
- [render(req, res, { page, fragment })](#renderreq-res--page-fragment-)
- [CSRF](#csrf)
- [Live updates](#live-updates)
- [Other exports](#other-exports)

</details>
<!-- docs-nav:end -->

`tagline:htmx` makes a `tagline:http` router answer htmx the way htmx expects
([ADR-0010](../adr/0010-htmx-pages-from-functions.md)). Pages load htmx from
the server with `page({ htmx: true })` from
[tagline:html](functions-html.md#htmx-attributes), and handlers answer htmx
requests with HTML fragments.

```js
import { Router } from "tagline:http";
import { html, page, hx } from "tagline:html";
import { htmx, render } from "tagline:htmx";
import { db } from "tagline:data";
import { randomUUID } from "tagline:crypto";

const app = new Router();
app.use(htmx());

const Item = (req, item) => html`<li id="item-${item.id}">${item.text}
    <button ${hx({ delete: req.url(`/items/${item.id}`), target: "closest li", swap: "outerHTML" })}>×</button></li>`;
const List = (req, items) => html`<ul id="items">${items.map((item) => Item(req, item))}</ul>`;

app.get("/", async (req, res) => {
    const items = (await db.query("items", { limit: 50 })).docs.map((doc) => ({ id: doc.id, ...doc.data }));
    return render(req, res, {
        page: () => page({ title: "Items", htmx: true }, html`
            <form ${hx({ post: req.url("/items"), target: "#items", swap: "beforeend" })}>
                <input name="text" required> <button>Add</button>
            </form>
            ${List(req, items)}`),
        fragment: () => List(req, items),
    });
});

app.post("/items", async (req, res) => {
    const id = randomUUID();
    await db.create("items", id, { text: req.body.text });
    res.hx.trigger("item-added");
    return Item(req, { id, text: req.body.text });
});

app.delete("/items/:id", async (req) => {
    await db.delete("items", req.params.id);
    return "";
});

export const handler = app.handler();
```

Deploy it with `--request --public --documents items=rw` and open
`/fn/<tenant>/<name>/`.

A fuller example is [board.js](../../functions/examples/board.js): a live
board with CSRF, a 422 form, triggers, a redirect and SSE updates. Deploy it
with `functions/examples/deploy.sh board` and check it with
`functions/examples/htmx-smoke.sh`, which calls it the way htmx does.

[todo.js](../../functions/examples/todo.js) is a shared todo list with
sign-in. Its state is a [tagline:redux](functions-redux.md) slice kept in an
entity store; [tagline:underscore](functions-underscore.md) filters and
counts the todos. It has two users:

- `alice` has the `read` and `write` roles.
- `bob` has only `read`; his changes get 403 in `#errors`.

Passwords are Argon2id hashes in a secret, and sessions are signed cookies.
The stylesheet is a [tenant static asset](tenant-static-assets.md).

Deploy it with `functions/examples/deploy.sh todo`, which prints the
passwords; set `TODO_ALICE_PASSWORD` and `TODO_BOB_PASSWORD` to choose them.
With those set, `functions/examples/todo-smoke.sh` checks it.

## htmx()

`app.use(htmx(options))` adds `req.htmx` and `res.hx` to every request. For
requests htmx sent (`HX-Request: true`), it also changes redirects and
errors as described below.

| Option | Default | Does |
|---|---|---|
| `errorTarget` | `"#errors"` | Where error fragments go. `page({ htmx })` writes `<div id="errors" role="alert">`. `null` keeps htmx's target |
| `renderError` | `<p class="error">message</p>` | `({ status, message, details, error }, req)` returns the error fragment |

### req.htmx

| Field | From | Value |
|---|---|---|
| `request` | `HX-Request` | True when htmx sent the request |
| `boosted` | `HX-Boosted` | True for `hx-boost` links and forms |
| `historyRestore` | `HX-History-Restore-Request` | True when htmx restores history without a cache |
| `target` | `HX-Target` | The `id` of the target element, or `null` |
| `trigger`, `triggerName` | `HX-Trigger`, `HX-Trigger-Name` | The `id` and `name` of the element that triggered it |
| `currentUrl` | `HX-Current-URL` | The browser's URL |
| `prompt` | `HX-Prompt` | The answer to `hx-prompt` |

These come from the browser: treat them as user input.

### res.hx

Each method sets one response header and returns `res.hx`, so calls chain.

| Method | Header | Does |
|---|---|---|
| `trigger(name \| { name: detail }, { after })` | `HX-Trigger`, or `-After-Swap`, `-After-Settle` with `after: "swap"` or `"settle"` | Triggers client events. Calls accumulate |
| `pushUrl(url \| false)` | `HX-Push-Url` | Pushes a URL into the history |
| `replaceUrl(url \| false)` | `HX-Replace-Url` | Replaces the URL in the location bar |
| `refresh()` | `HX-Refresh` | Reloads the page |
| `location(path \| spec)` | `HX-Location` | Navigates without a full reload; `spec` is `{ path, target, swap, ... }` |
| `redirect(url)` | `HX-Redirect` | Loads `url` as a full page |
| `retarget(selector)` | `HX-Retarget` | Swaps into another element |
| `reswap(spec)` | `HX-Reswap` | Swaps another way, e.g. `"outerHTML"` |
| `reselect(selector)` | `HX-Reselect` | Swaps only part of the response |

Values must be printable ASCII, so a value cannot add headers;
percent-encode URLs. Event details in JSON may hold any text.

### Redirects

htmx follows a 3xx inside its request and swaps the page it lands on into
the target element. So for htmx requests `res.redirect(url)` answers 200
with `HX-Location: url` when `url` is on this server (relative, or the
request's host), and `HX-Redirect: url` otherwise. Other requests still get
the 3xx.

### Errors

When a handler of an htmx request throws, or no route matches:

- the status stays (404, 500, ...);
- the body is the `renderError` fragment, as HTML, with the message escaped;
  5xx messages are the generic status text;
- `HX-Retarget` is `errorTarget` and `HX-Reswap` is `innerHTML`, so the
  fragment lands in `#errors`.

A 422 keeps htmx's target: throw `new HttpError(422, ...)` or answer
`res.status(422).send(form)` to re-render a form with its validation
messages. Requests not sent by htmx get the JSON errors of `tagline:http`.

htmx swaps error responses only with the `responseHandling` that
`page({ htmx })` configures; see
[tagline:html](functions-html.md#htmx-attributes).

## render(req, res, { page, fragment })

Sends `fragment` to htmx requests that are not boosted and not history
restores, and `page` otherwise. Either may be a value or a function (sync or
async) that returns one, so only the chosen one is built. It adds
`HX-Request` to `Vary`, so caches keep the two answers apart.

## CSRF

Pages that change data with cookies in play need protection from other
sites posting to them. `csrf()` gives it to forms and htmx requests alike:

```js
import { secrets } from "tagline:secrets";
import { htmx, csrf, csrfField } from "tagline:htmx";

app.use(htmx(), csrf({ secret: () => secrets.require("csrf-key") }));

app.get("/", (req) => page({ title: "Items", htmx: true, csrf: req.csrfToken }, html`
    <form method="post" action="${req.url("/items")}">${csrfField(req)} ...</form>`));
```

Create the secret once, e.g. `tagline-fn secret set <tenant> csrf-key
"$(openssl rand -base64 32)"`, and deploy the function with
`--secret csrf-key`.

- **Requests that change data.** Any method but GET, HEAD and OPTIONS is
  refused with 403 when:
  - the browser says it came from another site: `Sec-Fetch-Site` is not
    `same-origin`, or, without that header, `Origin` names another host
    than `Host`;
  - or it carries no valid token in the `X-CSRF-Token` header or the
    `_csrf` form field.

  Clients that send neither `Sec-Fetch-Site` nor `Origin`, such as curl,
  still need the token. The `_csrf` field is removed from `req.body`.
- **The token.** The first request gets a random cookie, `tagline-csrf`
  (`HttpOnly`, `SameSite=Lax`, `Path=/`). On HTTPS (`X-Forwarded-Proto:
  https`) it is `__Host-tagline-csrf` and `Secure`, so subdomains cannot
  set it. The token is an HMAC-SHA256 of the cookie with the secret, in
  `req.csrfToken`; it needs no storage, and other functions on the server
  derive different tokens from the same cookie with their own secrets.
- **Sending it.** `page({ csrf: req.csrfToken })` writes
  `hx-headers='{"X-CSRF-Token": ...}'` on `<body>`, so every htmx request of
  the page sends it. `csrfField(req)` is the hidden input for plain forms.
- **Failures.** A refused htmx request gets the error fragment in
  `#errors`, as for any error with `htmx()`. A missing or empty secret fails
  the request with 500; it never skips the check. `csrf()` without
  `secret` throws when the app is built.
- **Rotating the secret** invalidates the tokens of open pages: their next
  request gets 403 until they reload.

Same-origin is judged against the `Host` header the function receives. A
proxy that rewrites `Host` must also pass `Sec-Fetch-Site` through, which
modern browsers send and which is checked first.

## Live updates

A page can follow a [stream](../adr/0009-streams-sse-and-websocket-fan-out-from-functions.md)
channel: any function, worker or schedule that publishes HTML to the channel
updates every open page.

```js
import { publish, streamToken } from "tagline:events";

app.get("/", (req) => page({ title: "Board", htmx: { extensions: ["sse"] } }, html`
    <ul ${hx({
        ext: "sse",
        sseConnect: `/stream/${req.context.tenant}/board?token=${streamToken("board")}`,
        sseSwap: "card",          // the event type to swap in
        swap: "beforeend",
    })}></ul>
    <form ${hx({ post: req.url("/cards"), swap: "none" })}>
        <input name="text"> <button>Add</button>
    </form>`));

app.post("/cards", (req) => {
    publish("stream:board", "card", String(html`<li>${req.body.text}</li>`));
    return "";
});
```

Deploy it with `--publish stream:board`. For channels that are named at run
time, such as one per user, grant a prefix: `--publish 'stream:user-*'` covers
every channel that starts with `user-`. `stream:*` is not allowed.

- **`streamToken(channels, { ttlSeconds = 3600, send = false })`** in
  `tagline:events` returns a stream token for the invoking tenant.
  - `channels` is a channel name or an array of 1-16 names. The function
    needs a `stream:<channel>` publish grant for each; otherwise the call
    throws with `code: "permission-denied"`. `*` is not allowed.
  - `ttlSeconds` is 1-86400. `send: true` lets a WebSocket client send
    messages.
  - The server signs the token with the stream key; the key never reaches
    the function. Outside the server (`tagline-fn run`) the call throws with
    `code: "unavailable"`.
- **`streamSubscribers(channel)`** in `tagline:events` returns the number of
  open streams of each channel that has any: `{ "user-ann": 2 }`. `channel`
  is a name, or a prefix followed by `*` for all channels that start with it.
  It needs a publish grant that covers them; otherwise it throws with
  `code: "permission-denied"`. In a function that a `disconnect` started, the
  connection is no longer counted. Outside the server it throws with
  `code: "unavailable"`.
- **Publishing HTML.** Publish the fragment as a string:
  `String(html`...`)`. SSE sends each line as a `data:` line, and the sse
  extension joins them back. Events are at most 64 KiB.
- **Events.** `sse-swap="<type>"` swaps the events of that type.
  `hx-trigger="sse:<type>"` on a child makes a request when one arrives.
  The hub sends `_gap` when a reconnecting page missed events: reload what
  it shows with `hx-trigger="sse:_gap"` on an element with `hx-get`.
- **WebSocket.** `htmx: { extensions: ["ws"] }` also loads `tagline-ws`, an
  extension that unwraps the hub's `{"id","type","data"}` frames for htmx.
  Use both: `hx-ext="ws, tagline-ws" ws-connect="/stream/<tenant>/<channel>?token=..."`
  with a token issued with `send: true`.
  - A form with `ws-send` sends its values, plus a `HEADERS` object, as a
    JSON message. A function with a `stream` trigger on the channel gets it
    as `event.message`.
  - The function answers with `publish("stream:<channel>@<connectionId>",
    type, String(fragment))`, or everyone with `stream:<channel>`. The ws
    extension swaps each element of the fragment out of band, by its `id`.
  - Data that is not text (JSON) is not swapped. The hub's `_gap` and
    `_error` events are triggered on the socket element as `tagline:gap` and
    `tagline:error`.
- **Tokens expire and restarts.** A token in a page lasts `ttlSeconds`.
  Without `TAGLINE_STREAM_SECRET`, the server signs with a random key, so a
  restart invalidates every token, and open pages fail to reconnect (401).
  Set the secret on servers that serve pages, and reload long-lived pages
  when the connection fails:
  `page({ ..., bodyAttributes: { "hx-on:htmx:sse-error": raw("setTimeout(() => location.reload(), 5000)") } }, body)`
  (`hx-on` runs JavaScript, so it takes `raw` markup you wrote).
  Tokens sit in the page and in its URL requests; keep them short-lived and
  read-only unless the page sends.

## Other exports

| Export | Does |
|---|---|
| `htmxRequest(req)` | The `req.htmx` object, without the middleware |
| `isHtmx(req)` | True when `render` would send the fragment |
| `htmxResponse(res)` | The `res.hx` object, without the middleware |
| `varyOnHtmx(res)` | Adds `HX-Request` to `Vary` |
| `csrf(options)`, `csrfField(req)` | See [CSRF](#csrf). Options: `secret` (a string, a promise, or a function returning either), `cookie` (`"tagline-csrf"`), `header` (`"x-csrf-token"`), `field` (`"_csrf"`) |
