# Workflows

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Definitions](#definitions)
- [API](#api)
- [Tasks](#tasks)
- [Limits](#limits)
- [Errors](#errors)
- [Observability](#observability)

</details>
<!-- docs-nav:end -->

A workflow is a state machine over functions, declared as JSON: the order
of the steps, their retries and fallbacks, branches, waits and joins. The
server runs each run durably, one transition per transaction through the
outbox. The decision and its reasons are in
[ADR-0016](../adr/0016-workflows-declared-state-machines-over-functions.md).
The example is
[`functions/examples/order-flow/`](../../functions/examples/order-flow/),
deployed with `deploy.sh order-flow` and checked with
[`order-flow-smoke.sh`](../../functions/examples/order-flow-smoke.sh).

## Definitions

A definition has a `start` state and its `states`, by name:

```json
{
  "start": "validate",
  "states": {
    "validate": {"type": "task", "function": "order-flow-validate", "resultPath": null, "next": "price",
                 "catch": [{"errors": ["invalid-order"], "next": "rejected", "resultPath": "$.problem"}]},
    "price":    {"type": "task", "function": "order-flow-price", "inputPath": "$.items", "resultPath": "$.pricing", "next": "route"},
    "route":    {"type": "choice", "choices": [{"path": "$.pricing.total", "gt": 1000, "next": "review"}], "default": "reserve"},
    "reserve":  {"type": "task", "function": "order-flow-reserve", "resultPath": "$.reservation", "next": "store",
                 "retry": [{"errors": ["busy"], "maxAttempts": 3, "backoffMs": 200}],
                 "catch": [{"errors": ["out-of-stock"], "next": "review", "resultPath": "$.problem"}]},
    "review":   {"type": "pass", "result": "review", "resultPath": "$.status", "next": "store"},
    "store":    {"type": "task", "function": "order-flow-store", "end": true},
    "rejected": {"type": "fail", "error": "invalid-order"}
  }
}
```

### States

| Type | Does | Fields besides `type`, `comment`, `inputPath`, `outputPath` |
| --- | --- | --- |
| `task` | Invokes a function with the state's input; its return value is the result. | `function`, `resultPath`, `retry`, `catch`, `next` or `end` |
| `choice` | Goes to the `next` of the first rule that holds, else `default`. | `choices`, `default` |
| `wait` | Waits, then goes on with its input. | `seconds` or `untilPath`, `next` or `end` |
| `parallel` | Runs each branch as a child run; the result is their outputs, in branch order. | `branches`, `resultPath`, `retry`, `catch`, `next` or `end` |
| `pass` | Passes its input on, or a fixed `result`. | `result`, `resultPath`, `next` or `end` |
| `succeed` | Ends the run; its input is the run's output. | |
| `fail` | Ends the run as failed. | `error`, `cause` (no other fields) |

State names are letters, digits, `-` and `_`, at most 64, unique within
their machine (a branch has its own). Unknown fields are refused.

### Data flow

Paths are `$` (the whole value), `$.a.b` and `$.a[0]`.

1. `inputPath` (default `$`) selects the state's input from the run's data.
2. The state runs on that input and gives a result.
3. `resultPath` sets the result in the input: `$` (the default) replaces
   it, `$.a.b` sets a field (missing objects are created), `null` discards
   the result.
4. `outputPath` (default `$`) selects what the next state gets.

A `pass` without `result`, a `wait` and a `choice` have no result: their
input goes on, through `outputPath`. A path that names nothing fails the
run with `invalid-path`; a `resultPath` through a value that is not an
object, or past the end of a list, with `invalid-result-path`.

### Retry and catch

`task` and `parallel` states take `retry` and `catch` rules. They apply to
the state's failure: the error code a function threw (`e.code`, a string
of at most 128 bytes), or else the failure kind (see [Errors](#errors)).
`"*"` in `errors` matches any code.

| Retry field | Default | Range |
| --- | --- | --- |
| `errors` | required | codes, or `"*"` |
| `maxAttempts` | 3 | 1 to 100: retries after the first attempt |
| `backoffMs` | 1000 | the first delay |
| `backoffRate` | 2 | 1 to 10: each delay is the previous one times this |

- The first retry rule whose `errors` match decides. While it has retries
  left, the state runs again after `backoffMs × backoffRate^(retries so
  far)`, at most a day; the attempts of a state count across its rules.
- Then the first catch rule whose `errors` match: `{"error", "cause"}` is
  set at its `resultPath` (default `$`) in the state's input, and the run
  goes to its `next`. The state's `outputPath` is not applied.
- Otherwise the run fails with the error.

The history records each failed attempt, retried or caught. A task sees
its attempt, from 1, in `context.workflow.attempt`.

### Choice rules

A `choices` entry is a rule and a `next`. A rule is `{"path": ..., <op>:
value}` with one operator, or a combination of rules, nested at most 8
deep:

| Operator | Holds when the value at `path` |
| --- | --- |
| `eq`, `ne` | equals, or does not equal, the JSON value (deeply; `1` equals `1.0`) |
| `lt`, `le`, `gt`, `ge` | compares so with a number, or a string by bytes; false across types |
| `isNull` | is null or missing (`true`), or is not (`false`) |
| `in` | equals one value of the list |
| `{"and": [rules]}`, `{"or": [rules]}`, `{"not": rule}` | as named |

A path that names nothing counts as null for `isNull` and makes every
other operator false, `ne` included. A `choice` reads its input (after
`inputPath`); the next state gets `outputPath` of it. No rule holding and
no `default` fails the run with `no-choice`.

### Wait

- `seconds`: 0 to 2,592,000 (30 days).
- `untilPath`: a path to a timestamp, milliseconds since the epoch or an
  RFC 3339 string (`2026-12-11T14:40:00Z`, `...+02:00`, fractions
  allowed). A time in the past does not wait; one more than 30 days away
  fails the run with `resource-exhausted`; a value that is not a
  timestamp, with `invalid-timestamp`.

The next step is queued for that time, and the relay wakes when it is due:
a wait ends within milliseconds of its time while the server is not busy.
Runs do not wait for each other: up to four of a tenant's runs, functions and
streams are served at once. After a restart, waits that ended meanwhile go
on at once.

### Parallel

`branches` is a list of `{start, states}` machines, at most 10. Each
branch runs as a child run with the state's input. The last branch to
end queues the parent's next step, with the outputs as a list in branch
order at `resultPath`. The first branch to fail cancels the others (and
their own branches) and fails the state with its error, which the
state's `retry` and `catch` handle; a retry starts every branch again.

### Validation

`PUT` refuses, with 400 `invalid_definition` and a message naming the
state (`"price" branch 1, state "tax"` inside a branch), a definition
where:

- a `next`, `default` or `start` names no state;
- a state is not reachable from `start`;
- some state has no path to `succeed`, `fail` or `"end": true` (a loop
  with a way out is allowed);
- a state other than `succeed`, `fail` and `choice` has neither `next`
  nor `"end": true`, or has both;
- the limits are exceeded: 100 states, 10 branches, nesting depth 3.

A `task` whose function is not deployed is 400 `function_not_found`. The
functions are checked again when a run starts.

## API

All under the admin login.

| Method and path | Does |
| --- | --- |
| `PUT /api/workflows/:tenant/:name` | Saves the definition (the body) as the next version: 201 with `{version, created}`, or 200 when it equals the current one, which is kept. At most 256 KiB. |
| `GET /api/workflows/:tenant` | Lists the tenant's workflows. |
| `GET /api/workflows/:tenant/:name` | The current definition and the versions. |
| `GET /api/workflows/:tenant/:name/versions/:version` | An older version. |
| `POST /api/workflows/:tenant/:name/rollback` | Makes a stored version current: `{"version"?}`, by default the previous one. Runs keep the version they started with. |
| `DELETE /api/workflows/:tenant/:name` | Deletes it; 409 `workflow_running` while a run has not ended. |
| `POST /api/workflows/:tenant/:name/runs` | Starts a run with `{"input"?, "runId"?}`: 202 `{runId, created}`. |
| `GET /api/workflows/:tenant/:name/runs` | Runs, newest first: `?status=`, `?limit=` (1-100, default 50), `?before=<next>`. |
| `GET /api/workflows/:tenant/:name/runs/:runId` | One run: status, state, input, output or error and cause, trace ID, history, and the branch runs of its latest `parallel`. |
| `POST /api/workflows/:tenant/:name/runs/:runId/cancel` | Cancels a running run; 409 `run_ended` once ended, 409 `branch_run` for a branch. |

### Runs

- **Input**: any JSON, `{}` by default, at most 256 KiB.
- **Run ID**: a caller's is 1-64 letters, digits, `-`, `_` or `.`;
  without one, 32 hexadecimal characters are generated. A start with a
  known run ID of the same workflow answers `"created": false` and starts
  nothing; of another workflow, 409 `run_id_conflict`.
- **Version**: a run keeps the definition version current when it
  started, to its end.
- **Status**: `running`, then `succeeded`, `failed` or `cancelled`.
- **History**: each state's transition, type, attempt, status, output or
  error and cause, start and end; the last 100, outputs up to 16 KiB.
- **Branch runs** of a `parallel` are not listed with the workflow's
  runs; `GET` one by the run ID its parent shows.
- **Cancel** ends the run and its branch runs at once, with error
  `cancelled`. A function already running for it finishes, but its
  transition is not committed; a step queued for later does nothing.
- **Retention**: ended runs are kept 30 days. Each run created deletes up
  to 100 that ended before that, with their history.

### From a function

```js
import { start } from "tagline:workflow";
import { transaction } from "tagline:data";

export function handler(event) {
    let runId;
    transaction((tx) => {
        tx.db.set("orders", event.orderId, event);
        runId = start("order-flow", event, { runId: `order-${event.orderId}` });
    });
    return { runId };
}
```

- `start(name, input = {}, {runId})` returns the run ID at once.
- It needs the grant `"workflows": ["order-flow"]` in the manifest
  (`--workflow order-flow` on deploy); without it, it throws
  `permission-denied`; for a workflow that does not exist, `not-found`;
  in `tagline-fn run`, `unavailable`.
- Inside `transaction()` the run starts if and only if the transaction
  commits. The run is created when the relay delivers the start, a moment
  later, at the workflow's latest version then, on the function's trace;
  until then `GET` answers 404. A start that can no longer happen then
  (the workflow deleted, a function gone, the run ID taken by another
  workflow) is dropped with a `start_dropped` warning in the server log.
- A start counts against the invocation's published events (64).

### Command line

```sh
tagline-fn workflow deploy <tenant> <name> <definition.json>
tagline-fn workflow start <tenant> <name> [input-json] [--run-id <id>]
tagline-fn workflow runs <tenant> <name> [--status <status>] [--limit <n>] [--before <cursor>]
tagline-fn workflow run <tenant> <name> <run-id>
tagline-fn workflow cancel <tenant> <name> <run-id>
tagline-fn workflow list <tenant>
```

They take the server options of `tagline-fn deploy`.

## Tasks

Deploy a function that only workflows run with `--no-trigger`; otherwise it
gets an HTTP trigger too.

A task invokes the function's active version when its step runs:

- **event**: the state's input;
- **`context.trigger`**: `"workflow"`;
- **`context.workflow`**: `{name, runId, state, attempt}`;
- **trace**: the run's; the invocation ID is the step's,
  `wf:<runId>:<transition>`.

A task runs **at least once**: a crash or a restart after the function
ran, but before its transition committed, runs it again. Make a task that
writes idempotent, keyed by `runId` and state: set a document under an ID
built from them (as `order-flow-reserve` does), or check what an earlier
attempt left. A function deployed with no trigger (`"triggers": []`) can
only be run by a workflow.

## Limits

| Limit | Value |
| --- | --- |
| States per machine | 100 |
| Branches per `parallel` | 10 |
| Nesting depth (top level is 1) | 3 |
| Choice rule nesting | 8 |
| Definition size | 256 KiB |
| Run input and data | 256 KiB |
| Transitions per run | 1,000 |
| Run duration | 30 days |
| A wait, or a time in `untilPath` | 30 days |
| A retry's delay | a day |
| History kept per run | the last 100 transitions; outputs up to 16 KiB |
| Ended runs kept | 30 days |

Going past the transitions, data or duration limit fails the run with
`resource-exhausted`.

## Errors

A run's `error` is one of:

| Error | Where from |
| --- | --- |
| a function's `e.code` | a task threw an error with a `code` |
| `exception`, `timeout`, `cpu-time`, `out-of-memory`, `never-settled`, `invalid-input`, `load-failed`, `internal` | a task failed with this kind and no code |
| `invalid-result` | a task returned a value that is not JSON or is too large |
| `function-not-found` | a task's function is no longer deployed |
| a `fail` state's `error` | the run reached it |
| `invalid-path`, `invalid-result-path` | a path names nothing, or `resultPath` cannot be set |
| `no-choice` | no `choice` rule held and there is no `default` |
| `invalid-timestamp` | `untilPath` names a value that is not a timestamp |
| `resource-exhausted` | a limit above |
| `cancelled` | the run was cancelled |
| `branch-failed` | (on a branch run) another branch failed first |

`retry` and `catch` see the first three rows; the others fail the run
directly. The `cause` is the first line of the error's message, or the
`fail` state's `cause`. An invocation dropped at shutdown is not a
failure: its step runs again after the restart.

## Observability

- Each run is one trace: `tagline-fn logs <tenant> --trace <traceId>`
  shows its task invocations, which have `trigger: workflow`.
- The server logs, under `workflows`, each run's start and end, each
  retry and caught error, cancels, pruning, and dropped starts.
