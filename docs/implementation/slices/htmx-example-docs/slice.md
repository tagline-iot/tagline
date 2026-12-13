# Implementation slice: htmx-example-docs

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

Ship an end-to-end htmx example function, a deploy script case and the
`functions-htmx` reference page, link them from existing references, and
move ADR-0010 to Accepted.

## Requirement IDs

ADR-0010 Consequences, slice 6

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0010 — a tenant can build an interactive page from one function plus the served htmx file | [ADR-0010](../../../adr/0010-htmx-pages-from-functions.md); existing examples and `functions/examples/deploy.sh` cases (for example `redux` → `workflow`); reference page style of `docs/reference/functions-*.md`. | `functions/examples/htmx-board.js` (name chosen by coding); `functions/examples/deploy.sh`; `docs/reference/functions-htmx.md`; links from `functions-html.md`, `functions-http-router.md`, ADR-0009 streams reference sections; `docs/adr/0010-...md` status; `docs/adr/README.md` index. | The example uses `page({ htmx, csrf })`, `htmx()`, `csrf()`, `render`, `hx()`, a 422 form re-render, `res.hx.trigger`, and an SSE-updated list fed by `publish`; a scripted smoke run (curl) against a local server shows: page load with the htmx script, fragment on `HX-Request`, 403 without CSRF token, 200 with it, `HX-Location` on redirect, and a `stream:` event after a create. A manual browser run is recorded. | `make tagline-host-ci`; `dokku check --format json` with no new errors; smoke script output recorded in the testing handoff. |

## Scope

### Included

- The example, the deploy case and the smoke script.
- `docs/reference/functions-htmx.md`: setup, request and response helpers,
  rendering, errors, CSRF, live updates, escaping rules, and limits.
- Status change of ADR-0010 to Accepted once slices 1–5 are merged and
  the owner accepts it: left to the owner (still Proposed).
- The example is `functions/examples/board.js` with the `board` case in
  `deploy.sh` (`htmx` names the case) and `functions/examples/htmx-smoke.sh`.
  The reference page was written along with slices 3-5.

### Excluded

- New runtime behaviour; any gap found here goes back to the owning slice.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | Smoke script against a local server; then `make tagline-host-ci` | Passed: `deploy.sh board` then `htmx-smoke.sh` against a local server, 10/10 checks (page, fragment and Vary, 403 without token and cross-site, add with trigger, card on the stream as escaped HTML, 422 form, count, HX-Location, 404 fragment). Host CI exit 0. Browser run not yet done. |
| Documentation | always | `dokku check --format json` | Passed: no new issues. |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass` (browser check and ADR acceptance pending)

## Failure, restart, and resource cases

- The example creates its CSRF secret through the CLI in `deploy.sh`, so a
  fresh deployment does not fail at startup.
- After a server restart without `TAGLINE_STREAM_SECRET`, the example page
  reloads on `htmx:sseError`; the smoke notes show it.

## Remaining limitations

- The example has no login; it demonstrates CSRF, not authentication.

## Slice sizing

One documentation and example slice that closes ADR-0010; it runs last
because it exercises every earlier slice together.
