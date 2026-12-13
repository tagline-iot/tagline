# tagline:mustache and tagline:marked

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

Two libraries for HTML pages, built into the functions runtime:

- `tagline:mustache` is [mustache.js](https://github.com/janl/mustache.js)
  4.2.0, for logic-less `{{templates}}` kept apart from code.
- `tagline:marked` is [marked](https://marked.js.org) 18.4.1, for turning
  Markdown into HTML.

Both are the libraries' own ES module builds, vendored unchanged with their
MIT licenses in [functions/src/js/vendor](../../functions/src/js/vendor/mustache/README.md).
Their documentation applies as it is. For HTML built in code, see
[tagline:html](functions-html.md).

## tagline:mustache

```js
import Mustache from "tagline:mustache";

const template = `<h1>{{title}}</h1>
<ul>{{#notes}}<li>{{text}}</li>{{/notes}}{{^notes}}<li>No notes</li>{{/notes}}</ul>
{{> footer}}`;

app.get("/", async (req, res) => {
    const notes = (await db.query("notes", { limit: 20 })).docs.map((doc) => doc.data);
    res.type("html").send(Mustache.render(template, { title: "Notes", notes }, { footer: "<footer>{{title}}</footer>" }));
});
```

- `{{name}}` is HTML-escaped; `{{{name}}}` and `{{& name}}` are not, so use
  them only for trusted markup.
- Partials are passed in as strings, the third argument of `render`.
  Functions cannot read files, so templates live in the function's code or
  come from documents or KV.
- Mustache interprets templates and never compiles them to code, so a
  template from a document cannot run code. It can still output whatever
  the unescaped tags allow.
- `Mustache.render` returns a string. Send it with `res.type("html").send(...)`,
  or wrap it in `raw()` from `tagline:html` to embed it in an `html` template.
- Importing costs about 0.3 ms per invocation in a release build.

## tagline:marked

```js
import { marked } from "tagline:marked";
import { html, raw, page } from "tagline:html";

app.get("/about", () => page({ title: "About" }, html`<article>${raw(marked.parse(aboutMarkdown))}</article>`));
```

marked passes HTML inside the Markdown through untouched, along with
`javascript:` links: `<script>`, `onerror=` and the rest all survive. That
is fine for Markdown you wrote. For Markdown from users, use an instance
that escapes raw HTML and filters URLs. A runtime test runs this recipe:

```js
import { Marked } from "tagline:marked";
import { escape, safeUrl } from "tagline:html";

const safeMarkdown = new Marked({
    walkTokens(token) {
        if (token.type === "link" || token.type === "image") token.href = safeUrl(token.href);
    },
    renderer: {
        html(token) { return escape(token.text); },
    },
});

const body = safeMarkdown.parse(comment.text);   // HTML shown as text; javascript: links become #
```

Importing marked costs about 8 ms of CPU time per invocation in a release
build. Unlike the other built-in modules, most of that is not parsing:
marked builds dozens of regular expressions when it loads, and QuickJS
compiles them at that point. Parsing is fast afterwards, about 0.35 ms for
a short document. Import it only in functions that render Markdown, and
when the Markdown rarely changes, store the rendered HTML with the
document instead of rendering on every request.
