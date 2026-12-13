# tagline:html

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Values](#values)
- [htmx attributes](#htmx-attributes)
- [Exports](#exports)
- [Layouts and partials](#layouts-and-partials)
- [Limits](#limits)

</details>
<!-- docs-nav:end -->

`tagline:html` builds HTML pages in functions from JavaScript template
literals. Every interpolated value is escaped, so request data cannot inject
markup or scripts. Components are plain functions, and lists are arrays.
There is no build step and no template language to learn. For templates
kept apart from code, or Markdown, see
[tagline:mustache and tagline:marked](functions-mustache-and-marked.md).

```js
import { Router } from "tagline:http";
import { html, page } from "tagline:html";

const app = new Router();

const Note = (note) => html`<li class="note">${note.text}</li>`;

app.get("/", async (req) => {
    const notes = (await db.query("notes", { limit: 20 })).docs.map((doc) => doc.data);
    return page({ title: "Notes", styles: ["https://cdn.example/notes.css"] }, html`
        <h1>Notes</h1>
        <ul>${notes.map(Note)}</ul>
        <a href="${req.query.next}">More</a>`);
});

export const handler = app.handler();
```

The router sends an `html` value as `text/html; charset=utf-8`, whether the
handler returns it or passes it to `res.send`.

## Values

| Interpolated value | Renders as |
|---|---|
| A string, number or other value | Escaped text: `& < > " ' \`` become entities |
| The result of `html`, `raw` or `attrs` | As it is: it is already markup |
| An array | Each item, rendered by these rules, concatenated |
| `null`, `undefined`, `false`, `true` | Nothing, as in JSX: `${user && html`<b>${user}</b>`}` |
| A function or a Promise | An error: call the component, or `await` the value first |

Two attribute rules apply on top of escaping:

- A value in a URL attribute (`href`, `src`, `action`, `formaction`,
  `poster`, `cite`, `background`, `xlink:href`) must be an `http`, `https`,
  `mailto` or `tel` URL, or relative. Anything else, such as
  `javascript:alert(1)`, becomes `#`.
- A value written directly after `=`, as in `<input value=${v}>`, is quoted
  for you.

## htmx attributes

htmx acts on attributes in every fragment it swaps in, so `html` treats them
by what they do ([ADR-0010](../adr/0010-htmx-pages-from-functions.md)). The
rules also apply with a `data-` prefix, in any letter case, and in `attrs`.

| Attributes | Interpolated values |
|---|---|
| `hx-get`, `hx-post`, `hx-put`, `hx-patch`, `hx-delete`, `hx-push-url`, `hx-replace-url`, `sse-connect`, `ws-connect` | URL attributes, as above. `true` and `false` also work for `hx-push-url` and `hx-replace-url` |
| `hx-on*` (`hx-on:click`, `hx-on::after-request`, ...), `hx-vals`, `hx-vars`, `hx-headers`, `hx-trigger` | Only `html`/`raw` results and numbers, anywhere in the value. Anything else throws a `TypeError` |
| Other `hx-*`, such as `hx-target`, `hx-swap` | Escaped, like any attribute |

The second row exists because htmx evaluates JavaScript there: `hx-on`
handlers, `js:` values in `hx-vals`, and `[...]` filters in `hx-trigger`.
A user value in one of them would run in the visitor's browser even though
it is escaped. `hx-trigger="every ${seconds}s"` still works, since numbers
are allowed.

Build these attributes with `hx`, which is safe for any values:

```js
html`<button ${hx({
    post: req.url("/items"),      // URL rule
    target: "#list",
    swap: "beforeend",
    vals: { id: item.id },        // JSON-encoded object
    trigger: "click once",        // no [...] filters
})}>Add</button>`;
```

`hx` options are the attribute names in camelCase without `hx-`: `get`,
`post`, `put`, `patch`, `delete`, `target`, `swap`, `select`, `selectOob`,
`pushUrl`, `replaceUrl`, `confirm`, `prompt`, `indicator`, `include`,
`params`, `sync`, `encoding`, `disabledElt`, `disinherit`, `inherit`,
`preserve`, `validate`, `boost`, `history`, `historyElt`, `ext` (a string or
an array), `trigger`, `vals`, `headers` (plain objects), `sseConnect`,
`sseSwap`, `sseClose`, `wsConnect` and `wsSend`. An unknown option throws.
Write `hx-on:*` handlers as literal template text.

`page({ htmx: true })` loads htmx from the server
(`/_tagline/htmx/<version>/htmx.min.js`, exported as `HTMX_PATH`), and
`htmx: { extensions: ["sse", "ws"] }` also loads those extensions (`ws`
with `tagline-ws`, see [live updates](functions-htmx.md#live-updates)). It
writes an `htmx-config` meta element with `HTMX_CONFIG`:

- `selfRequestsOnly: true`;
- `historyCacheSize: 0`, so pages are not copied to `localStorage`;
- `responseHandling` that swaps 2xx, and also 4xx and 5xx as errors, so
  error fragments render, while 204 swaps nothing.

Override keys with `htmxConfig`. The body starts with
`<div id="errors" role="alert"></div>` for error fragments; pass
`htmx: { errors: false }` to leave it out.

## Exports

| Export | Does |
|---|---|
| `` html`...` `` | The template tag. Returns a `SafeHtml` |
| `page(options, body)` | A whole document: doctype, `<meta charset>`, viewport, and the body. `options`: `title`, `lang` (`"en"`), `head` (more `html` for `<head>`), `styles` and `scripts` (URLs), `bodyAttributes` (as for `attrs`), `htmx` and `htmxConfig` (see [htmx attributes](#htmx-attributes)), `csrf` (a token from [tagline:htmx](functions-htmx.md#csrf), sent with every htmx request) |
| `hx(options)` | htmx attributes from an object, safe for any values |
| `HTMX_PATH`, `HTMX_CONFIG` | Where the server serves htmx, and the config `page({ htmx })` writes |
| `attrs(object)` | Attributes from an object: `<input ${attrs({ name: "q", value, disabled: !editable })}>`. `null`, `undefined` and `false` leave an attribute out, and `true` writes it bare. Arrays are joined with spaces, for `class`, and `style` may be an object (`{ fontSize: "2em" }`) |
| `raw(markup)` | Marks a string as trusted HTML. Never pass it anything that came from a request, a document or a user |
| `escape(value)` | The escaped string, for building HTML by hand |
| `safeUrl(url)` | `url` when it is safe for a link, otherwise `#` |
| `SafeHtml`, `isSafeHtml(value)` | The class of `html` results. Its `toString()` and `toJSON()` return the markup |

## Layouts and partials

A layout is a function that takes the content:

```js
const layout = (title, content) => page({ title, styles: ["/fn/acme/site/app.css"] }, html`
    <header><a href="/fn/acme/site">Home</a></header>
    <main>${content}</main>`);

app.get("/about", () => layout("About", html`<p>Plain HTML, escaped values.</p>`));
```

Forms post back to the same function. With `--request`, `req.body` is the
parsed form when the content type is `application/x-www-form-urlencoded`.
Serve stylesheets and scripts from elsewhere, such as a CDN or the server's
static files: a function's response body is limited to the function's
result size.

## Limits

`tagline:html` escapes for HTML text and quoted attribute values. It does
not make a value safe inside `<script>` or `<style>` elements or inside
event-handler attributes (`onclick`). Pass data to scripts through
`data-` attributes, which it escapes:
`<div data-state="${JSON.stringify(state)}">`.
