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

### Excluded

- Opening a browser.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd functions && zig build test`; a live session. | Not run. |
| Documentation | always | `dokku check --format json` | Not run. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`

## Failure, restart, and resource cases

- See [ADR-0013 Consequences](../../../adr/0013-debugger-for-functions-workers-and-jobs.md#consequences).

## Remaining limitations

- None recorded yet.

## Slice sizing

Small.
