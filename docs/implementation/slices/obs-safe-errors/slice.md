# Implementation slice: obs-safe-errors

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

Stop sending exception details to callers of public HTTP functions, give failures a structured error, and make engine errors report the failing line.

## Requirement IDs

ADR-0012 Errors, slice 1

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0012 Errors — structured errors, generic public responses with the invocation ID, correct lines for engine errors | [ADR-0012 Errors](../../../adr/0012-observability-for-functions-and-workers.md#errors); `describe()` and `FailureKind` in `functions/src/runtime.zig`; `writeResponse` and `HttpInvocation` in `src/app/functions/service.zig`; the trigger's `auth` in `src/app/http/impl/functions_handler.zig`; the vendored quickjs-ng 0.11.0 (`quickjs/build.zig.zon`). | See the source of truth. | Runtime tests: an engine `TypeError` in a nested function and after an `await` reports the failing line and column; the outcome carries `name`, `message` and `stack`. Service tests: a public trigger's failure answers the kind, a fixed message and `invocationId` with no stack; an admin trigger's failure keeps the details; timeouts keep 504. | `make tagline-host-test TAGLINE_TEST_FILTER='function'`; `cd functions && zig build test`; `make tagline-host-ci`; a live `curl` to a public function that throws shows no stack. |

## Scope

### Included

- `functions.runtime.splitError(text)` returns `name`, `message` and `stack` from a failure's text. `Outcome` and the sandbox protocol do not change.
- `writeResponse(res, outcome, invocation_id, detail)`: `detail` is true for admin-authenticated triggers. Without it the body is `{error, message, invocationId}` with a fixed message per kind.
- `invocation_failed` log lines gain `error_name`; the message stays the full text for the server log.
- Patch quickjs-ng so property access, calls on non-functions and other throwing operations record their source position (or move to an upstream release that does). Patches live in `quickjs/tools/patch_quickjs.zig`, which the build runs on the upstream `quickjs.c`; each must match exactly once or the build fails. A runtime test pins the lines.

### Excluded

- Invocation records, traces (later slices).
- Changing `tagline:http`'s own error bodies, which are already generic for 5xx.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='function'`; `cd functions && zig build test`; `make tagline-host-ci`; a live `curl` to a public function that throws shows no stack. | Passed: functions 79 + 8, quickjs 25/25, host CI exit 0. Live: a public function's 500 is `{error, message: "the function failed", invocationId}`; the same code behind admin auth returns `TypeError ... at inner (private.js:2:22)`; the server log has `error_name` and the same invocation ID. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465 existing). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0012 Consequences](../../../adr/0012-observability-for-functions-and-workers.md#consequences).

## Remaining limitations

- Element reads report the right line, but the optimizer can move the column to a neighbouring position on that line (for example constant keys, which become property reads).
- Variable initializers without a property read or call (`const v = missingName;`) still report the previous position.
- `tagline:http` handlers already answered 5xx with generic text; they now also get the invocation ID only through the `X-Invocation-Id` header.

## Slice sizing

One slice: a security fix plus the line-number fix, both small and testable on their own.
