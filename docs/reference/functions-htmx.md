# tagline:htmx

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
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

## Other exports

| Export | Does |
|---|---|
| `htmxRequest(req)` | The `req.htmx` object, without the middleware |
| `isHtmx(req)` | True when `render` would send the fragment |
| `htmxResponse(res)` | The `res.hx` object, without the middleware |
| `varyOnHtmx(res)` | Adds `HX-Request` to `Vary` |
