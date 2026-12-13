# Implementation slice: htmx-html-safety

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

Make `tagline:html` safe for htmx markup: htmx URL attributes go through
`safeUrl`, htmx code attributes refuse interpolated values, a new `hx()`
helper builds attributes safely, and `page({ htmx })` emits the htmx page
shell.

## Requirement IDs

ADR-0010 Page shell, Escaping, slice 2

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0010 Escaping — URL and code rules for `hx-*`, `sse-connect`, `ws-connect`; `hx()` builder; same rules in `attrs()` | [ADR-0010 Escaping](../../../adr/0010-htmx-pages-from-functions.md#escaping); current behaviour of `URL_ATTRIBUTE`, `html` and `attrs` in `functions/src/js/html.js`; [functions-html reference](../../../reference/functions-html.md). | `functions/src/js/html.js`; runtime tests in `functions/src/runtime.zig` (or the existing html test location); `docs/reference/functions-html.md`. | `hx-get="${"javascript:alert(1)"}"` renders `#`; relative and http(s) URLs pass; `hx-push-url="${true}"` renders `true`; interpolating a string into `hx-on:click`, `hx-on::after-request`, `hx-vals`, `hx-vars`, `hx-headers` and `hx-trigger` throws `TypeError`, quoted or unquoted, any letter case; a `raw()` or `hx()` value there is allowed; `attrs({"hx-vals": "js:x"})` throws; `hx({ vals: { a: "</x>" } })` produces escaped JSON that `JSON.parse` round-trips after unescaping; `hx({ trigger: "click[ctrlKey]" })` throws; existing html tests still pass unchanged. | `cd functions && zig build test --summary all` passes with the new cases, then `make tagline-host-ci`. |
| ADR-0010 Page shell — `page({ htmx, htmxConfig })` | [ADR-0010 Page shell](../../../adr/0010-htmx-pages-from-functions.md#page-shell); `page()` in `functions/src/js/html.js`; the version constant from `htmx-assets`. | `functions/src/js/html.js`; `functions/build.zig` if the version constant is passed in at build time. | `page({ htmx: true })` contains one `<script src="/_tagline/htmx/<version>/htmx.min.js" defer>`, the `htmx-config` meta with `selfRequestsOnly`, `historyCacheSize: 0` and the `responseHandling` list, and `<div id="errors" role="alert">`; `extensions: ["sse","ws"]` adds both extension scripts after htmx; an unknown extension throws; `htmxConfig` overrides keys and is JSON-escaped inside the attribute; `page()` without `htmx` is byte-identical to today. | Same as above. |

## Scope

### Included

- Extend the URL attribute set with `hx-get`, `hx-post`, `hx-put`,
  `hx-patch`, `hx-delete`, `hx-push-url`, `hx-replace-url`, `sse-connect`,
  `ws-connect`, keeping `true`/`false` for the push and replace attributes.
- A code-attribute check in `html` and `attrs` for `hx-on*` (both `hx-on:` and
  `hx-on-` spellings, including `hx-on::`), `hx-vals`, `hx-vars`,
  `hx-headers`, `hx-trigger`, also when written with a `data-` prefix.
- `hx(options)` returning `SafeHtml` attributes: `get/post/put/patch/delete`
  (URLs), `target`, `swap`, `select`, `selectOob`, `pushUrl`, `replaceUrl`,
  `confirm`, `indicator`, `include`, `boost`, `ext`, `vals` and `headers`
  (JSON), and `trigger` restricted to event names and documented modifiers.
- `page({ htmx, htmxConfig })` as described in the ADR, plus
  `htmx: { errors: false }` to leave out the `#errors` element for pages
  that place their own. `HTMX_PATH` and `HTMX_CONFIG` are exported; a
  runtime test checks `HTMX_PATH` against `htmx_assets.path_prefix`.
- Code attributes are detected anywhere inside the value, not only right
  after `=`: `html` tracks the open attribute of the current tag from the
  template's literal text (values are escaped, so they cannot open tags or
  quotes). Finite numbers are allowed, for `hx-trigger="every ${n}s"`.
- Update the html reference page with the new rules and why they exist.

### Excluded

- `tagline:htmx`, request/response headers, CSRF (`csrf` option of `page()`
  comes in `htmx-csrf`).
- Sanitising arbitrary user HTML; user markup is still escaped, not allowed.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test --summary all`; then `make tagline-host-ci` | Passed: functions 72 + 8 (two new runtime tests, bytecode test unchanged), host CI exit 0. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- The attribute-name detection must use the text just before the
  interpolation, like `URL_ATTRIBUTE` does today, and must not be fooled by
  whitespace, newlines or upper case before `=`.
- The `TypeError` message names the attribute and suggests `hx()` or `raw()`.
- Built-in module bytecode is regenerated by the build; the "built-in
  modules load from bytecode" test must still pass.

## Remaining limitations

- A developer can still bypass the check with `raw()`; that is deliberate
  and documented.
- `hx-trigger` restrictions apply to interpolated values; a literal written
  in the template is the developer's own code.

## Slice sizing

One slice: the escaping rules, the builder that satisfies them and the page
shell that loads htmx are tested through the same module and reference page.
