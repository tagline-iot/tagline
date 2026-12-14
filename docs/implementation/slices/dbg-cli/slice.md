# Implementation slice: dbg-cli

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

`tagline-fn debug`: create a session and print the DevTools URL and a VS Code attach entry.

## Requirement IDs

ADR-0013 Sessions and access, slice 5

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0013 Sessions and access | [ADR-0013 Sessions and access](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#sessions-and-access); `functions/src/remote.zig`. | See the source of truth. | CLI tests for argument parsing and the printed VS Code entry; a live session started from the CLI. | `cd functions && zig build test`; a live session. |

## Scope

### Included

- `tagline-fn debug <tenant> <function> [event] [--invocation <id>] [--worker <name>] [--version <n>]`.

Implemented as:

- `functions/src/remote.zig`: `tagline-fn debug <tenant> [function] [event-json] [--invocation <id>] [--worker <name>] [--version <n>] [--json]`. The function may be left out with `--invocation` or `--worker`. It prints when the session ends, the DevTools URL, a VS Code `launch.json` attach entry (`"type": "node"`, `websocketAddress`, `continueOnAttach`) and the WebSocket URL. `--json` prints the server's answer instead.
- Arguments are checked before the request: a target is needed, a function and `--worker` exclude each other, and so do an event and `--invocation`; the event must be JSON.

### Excluded

- Opening a browser.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; a live session. | Passed: functions 99 and CLI 13 tests (2 new: the request body and argument checks; the printed instructions). Live: against a server on port 9080, `tagline-fn debug acme calc '{"n":4}'` printed the entry; a CDP client attached with its `websocketAddress` and got the result `{"total":10}` and close code 1000; a second session got 409; a missing target exits with an argument error. Not run: attaching from Chrome DevTools or VS Code themselves. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- The CLI cannot close a session; use `DELETE /api/debug/<tenant>/<session>`, or wait for its limits.
- The printed entry has not yet been tried in VS Code itself.

## Slice sizing

Small.
