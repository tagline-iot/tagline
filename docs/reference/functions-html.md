# tagline:html

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Values](#values)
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

## Exports

| Export | Does |
|---|---|
| `` html`...` `` | The template tag. Returns a `SafeHtml` |
| `page(options, body)` | A whole document: doctype, `<meta charset>`, viewport, and the body. `options`: `title`, `lang` (`"en"`), `head` (more `html` for `<head>`), `styles` and `scripts` (URLs), `bodyAttributes` (as for `attrs`) |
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
