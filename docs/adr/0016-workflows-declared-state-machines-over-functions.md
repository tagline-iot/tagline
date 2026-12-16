# ADR-0016: Workflows: declared state machines over functions

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Context](#context)
- [Decision](#decision)
- [Consequences](#consequences)
- [Slices](#slices)

</details>
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-15  
## Context

Apps need to run several functions as one process: validate an order, price
it, charge it, notify someone, and handle what fails on the way. Today a
function can start another by publishing to `function:<name>` (ADR-0006),
and the example in `functions/examples/pipeline/` chains three functions
that way. The chain is durable, retried, atomic with each step's writes,
and one trace covers it. It lacks what AWS Step Functions users expect:

- the order of steps is spread over the functions' code, so changing it
  means editing and redeploying them;
- there is no record of a run as a whole: which step it is at, what each
  step returned, why it failed;
- a step that fails every retry ends as a dead outbox event; nothing routes
  it to a fallback or a compensating step;
- no branching on a step's result, no waiting (for a time), and no parallel
  branches joined into one result;
- each function must know its successor, and must publish to it itself.

Facts that shape the design:

- Function code and versions live in the control database (`functions`,
  `function_versions`), with the active version pinned when an invocation
  is queued.
- Each tenant database has its documents, its outbox, its relay thread and
  its invocation records. Outbox events carry `available_at_ms`, so an event
  can be queued for later; the relay retries with backoff and dead-letters
  after `max_attempts`.
- Invocations run on the worker pool, with limits on time, memory, event
  and result size; a function's return value is its result.
- A store is used by one thread (the assertion in kvstore); the relay
  thread opens its own, as for link actions (ADR-0015).
- Traces (ADR-0012) already follow invocations queued by other invocations.

## Decision

We will add **workflows**: a state machine declared once per tenant in JSON,
whose `task` states invoke functions. Each run is a row in the tenant
database, advanced **one transition per transaction** through the tenant's
outbox. Functions stay ordinary functions: they receive their input as the
event and return their output.

### Definitions

- `PUT /api/workflows/:tenant/:name` stores a new version of a definition,
  validated, in the control database (a migration in `src/app/migrations.zig`:
  `workflows`, `workflow_versions`), beside functions. `GET` lists and reads
  them; `DELETE` removes a workflow whose runs have ended.
- A definition, a subset of the Amazon States Language with our own names:

  ```json
  {
    "start": "validate",
    "states": {
      "validate": {"type": "task", "function": "order-validate", "next": "route",
                   "retry": [{"errors": ["timeout", "unavailable"], "maxAttempts": 3, "backoffMs": 1000}],
                   "catch": [{"errors": ["invalid-argument"], "next": "rejected"}]},
      "route":    {"type": "choice",
                   "choices": [{"path": "$.total", "gt": 1000, "next": "approve"}],
                   "default": "price"},
      "approve":  {"type": "wait", "seconds": 3600, "next": "price"},
      "price":    {"type": "parallel", "branches": [{"start": "tax", "states": {"...": {}}},
                                                   {"start": "stock", "states": {"...": {}}}],
                   "next": "done"},
      "done":     {"type": "succeed"},
      "rejected": {"type": "fail", "error": "rejected"}
    }
  }
  ```

- State types: `task`, `choice`, `wait`, `parallel`, `pass` (reshape data
  only), `succeed`, `fail`. Every state but `succeed` and `fail` has `next`
  or `end: true`.
- Data flow, per state, with JSONPath-like paths (`$`, `$.a.b`, `$.a[0]`):
  `inputPath` selects the state's input from the run's data, `resultPath`
  says where its result goes in the data (`$` replaces it, the default;
  `null` discards it), and `outputPath` selects what the next state gets.
- Validation at `PUT`: every `next` names a state, every state is reachable
  from `start`, a `task` names a deployed function, the graph has an end,
  and the limits hold (at most 100 states, 10 branches in a `parallel`,
  nesting depth 3). The functions are checked again when a run starts.
- A run uses the definition version current when it started, as an
  invocation uses the function version current when it was queued.
- The fields, as parsed (`src/app/workflows/definition.zig`):
  - every state: `type`, `comment`, `inputPath`, `outputPath` (both
    default `$`); `fail` has only `error` and `cause`;
  - `task`: `function`, `resultPath`, `retry`, `catch`; `parallel`:
    `branches` (each `{start, states}`), `resultPath`, `retry`, `catch`;
    `pass`: `result` (a fixed value; without it the input passes on) and
    `resultPath`; `wait`: one of `seconds` (0 to 30 days) and `untilPath`
    (a timestamp: milliseconds or RFC 3339);
  - a retry rule: `errors` (codes, or `"*"` for any), `maxAttempts`
    (default 3, at most 100), `backoffMs` (the first delay, default
    1000), `backoffRate` (default 2, 1 to 10); a catch rule: `errors`,
    `next`, `resultPath`;
  - a `choice` entry: a rule and `next`. A rule is `{path, <op>: value}`
    with one of `eq`, `ne`, `lt`, `le`, `gt`, `ge` (a number or a string),
    `isNull` (true or false), `in` (a list), or `{and: [rules]}`,
    `{or: [rules]}`, `{not: rule}`, nested at most 8 deep;
  - state names: letters, digits, `-` and `_`, at most 64, unique within
    their machine (a branch has its own); unknown fields are refused.
- "Has an end" means that from every state some path reaches `succeed`,
  `fail` or `"end": true`: a loop is allowed if it has a way out. A
  refusal is 400 `invalid_definition` (or `function_not_found`) with a
  message naming the state, inside a branch as `"price" branch 1, state
  "tax"`.
- The definitions API: `PUT /api/workflows/:tenant/:name` answers 201 with
  the new version, or 200 when the definition equals the current version,
  which is kept; `GET /api/workflows/:tenant` lists, `GET .../:name`
  answers the current definition with the list of versions, and
  `GET .../:name/versions/:version` an older one. Definitions are stored
  as compact JSON, at most 256 KiB.

### Runs

- `POST /api/workflows/:tenant/:name/runs` with `{"input": ...}` starts a
  run and answers 202 `{"runId"}`. A function starts one with `start(name,
  input)` from a new `tagline:workflow` module, inside or outside
  `transaction()`, given the grant `"workflows": ["name"]`; started in a
  transaction, the run exists if and only if the transaction commits. An
  optional `runId` given by the caller makes the start idempotent.
- `GET .../runs/:runId` answers the run: status (`running`, `succeeded`,
  `failed`, `cancelled`), current state, input, output or error, and its
  history (each state's start, end, attempt and result, the last 100).
  `GET .../runs` lists them by status. `POST .../runs/:runId/cancel`
  stops a run at its next transition.
- Runs live in the tenant database, in tables the app creates beside the
  outbox (`workflow_runs`, `workflow_history`), not in a document
  collection: functions cannot write them, and their size is bounded.
- As built (wf-runs): the start body is `{"input"?, "runId"?}`; `input`
  defaults to `{}` and is at most 256 KiB. A generated run ID is 32
  hexadecimal characters; a caller's is 1-64 letters, digits, `-`, `_`
  or `.`. A start with a known `runId` answers 202 with `"created": false`
  and starts nothing; the same `runId` on another workflow is 409
  `run_id_conflict`. The list is newest first, at most 100 a page
  (`?limit=`, default 50), and pages back with `?before=<next>`.
  `DELETE` of a workflow is 409 `workflow_running` while a run has not
  ended; ended runs stay in the tenant database.

### Execution

- Every step is an outbox event with destination `workflow:<name>`,
  event id `wf:<runId>:<transition>` (unique and stable), and the run and
  transition in its payload. The relay delivers it to a handler in the
  tenant runtime, which works on a store of its own, as link actions do.
- A transition is one transaction: read the run, check that the event's
  transition is the run's current one (a duplicate delivery finds it moved
  on and does nothing), apply the state, write the run and its history
  entry, and enqueue the next step. So each transition happens once, even
  though deliveries are at least once.
- `task`: the handler invokes the function on the worker pool with the
  state's input as its event, `context.trigger = "workflow"` and
  `context.workflow = {name, runId, state, attempt}`, on the run's trace.
  The function's return value is the result. The invocation runs at least
  once: a task that writes must be idempotent, keyed by `runId` and state.
- Failures: the function's error code (`e.code`), or the failure kind
  (`timeout`, `invalid-input`, `internal`, ...), is matched against the
  state's `retry` rules (attempts with backoff, as delayed outbox events),
  then its `catch` rules (go to a state, with the error put at
  `resultPath`). Unmatched, the run fails with that error. Retries are the
  workflow's: the outbox event itself succeeds once the failure is
  recorded.
- `wait`: the next step is queued with `available_at_ms` in the future
  (`seconds`, or `untilPath` naming a timestamp), at most 30 days.
- `choice`: comparisons on a path (`eq`, `ne`, `lt`, `le`, `gt`, `ge`,
  `isNull`, `in`) combined with `and`, `or` and `not`; the first that holds
  wins, else `default`, else the run fails with `no-choice`.
- `parallel`: each branch runs as a child run; the parent records how many
  it waits for. The transaction that ends the last branch queues the
  parent's next step with the branch outputs as an array, in branch order.
  A failed branch cancels the others and fails the `parallel` state, which
  its `retry` and `catch` handle.
- Limits per run: 1,000 transitions, 256 KiB of data, 30 days of total
  duration. Exceeding one fails the run with `resource-exhausted`.
- As built (wf-runs):
  - a task runs the function's active version when the step runs, as the
    step event's invocation (`wf:<runId>:<transition>`); its input is the
    state's input as the event, and `context.workflow` is
    `{name, runId, state, attempt}`;
  - a thrown value's `code` (a string of at most 128 bytes) is kept with
    the failure; without one the error is the failure kind with dashes
    (`exception`, `timeout`, `invalid-input`, ...), and the cause is the
    first line of the message. An invocation dropped at shutdown is not a
    failure: the step runs again after the restart;
  - the run fails, with the state named in the cause, on
    `invalid-path` (`inputPath` or `outputPath` names nothing),
    `invalid-result-path` (`resultPath` goes through a value that is not
    an object, or past the end of a list; missing objects are created),
    `invalid-result`, `function-not-found` and `resource-exhausted`;
  - `resultPath` sets the result in the state's input; `outputPath` then
    selects from that what the next state gets. `pass` without `result`
    passes its input on;
  - the history keeps each state's output or error up to 16 KiB;
  - `workflow:` is reserved: a function cannot be granted publish to it;
  - at start, the server opens the relay of every tenant that has
    workflows, so their runs resume.
- As built (wf-control-flow):
  - `retry` and `catch` apply to a task's failure: its error code, or
    `function-not-found` and `invalid-result`; not to the workflow's own
    errors (`invalid-path`, `resource-exhausted`, ...). `"*"` matches any;
  - the first `retry` rule whose `errors` match decides: `maxAttempts`
    counts retries after the first attempt, as in the Amazon States
    Language, and the attempts of the state count across its rules. The
    delay is `backoffMs × backoffRate^(retries so far)`, at most a day;
  - a retry, a `wait` and a backoff are a step queued with
    `available_at_ms` in the future; the relay finds it on its next scan
    (every second by default). `context.workflow.attempt` counts the
    state's attempts, and each attempt is its own invocation;
  - a caught error puts `{"error", "cause"}` at the rule's `resultPath`
    (default `$`) in the state's input and goes on to its `next`; the
    state's `outputPath` is not applied. The history records the failed
    attempt, the retry or the catch, with the error;
  - `choice` reads the state's input (after `inputPath`); the next state
    gets `outputPath` of it. `eq`, `ne` and `in` compare JSON values
    deeply, numbers by value (`1` equals `1.0`); `lt`, `le`, `gt` and `ge`
    compare numbers with numbers and strings with strings by bytes, and
    are false across types. A path that names nothing counts as null for
    `isNull` and makes every other comparison false, `ne` included;
  - `wait` with `untilPath` takes milliseconds since the epoch or an
    RFC 3339 string; a time in the past does not wait, a value that is
    not a timestamp fails the run with `invalid-timestamp`, and more than
    30 days with `resource-exhausted`. A `wait` with `"end": true` waits,
    then ends the run with its output in a second transition.
- As built (wf-parallel):
  - a `parallel` state's transition starts a run of each branch, with the
    state's input, the run's trace id and version, and makes the parent
    wait, in one transaction. A branch's run has its own id, history and
    limits; it is not listed with the workflow's runs, and the parent's
    view names the branch runs of its latest `parallel` state;
  - a branch that ends well stores its output and counts itself off in
    the transaction of its last transition. Branches of a tenant end one
    transaction at a time, so exactly one sees the count reach zero and
    queues the parent's join step; the join puts the outputs, in branch
    order, at the state's `resultPath`;
  - the first branch to fail stops the parent's wait with its error and
    cause, and cancels the other branches and their own branches
    (`cancelled`, error `branch-failed`) in the same transaction. A
    function already running in a cancelled branch finishes, but its
    transition is not committed. The parent's `retry` and `catch` handle
    the error as for a task: a retry starts every branch again;
  - nesting is bounded by the definition's depth limit (3 levels).
- As built (wf-functions):
  - `start(name, input = {}, {runId})` from `tagline:workflow` returns the
    run ID (32 hex characters when none is given) at once. It needs the
    grant (`"workflows": ["name"]` in the manifest, `--workflow name` on
    deploy) and a workflow of that name, else it throws `permission-denied`
    or `not-found`; in `tagline-fn run` it throws `unavailable`;
  - the start is an outbox event (type `workflow.start` to
    `workflow:<name>`) in the function's transaction, or its own when none
    is open; it counts against the invocation's published events. The
    relay creates the run from it, at the workflow's latest version then,
    on the function's trace. Until then the run is not found. A start
    that can no longer happen (the workflow deleted, a task's function
    gone, the run ID taken by another workflow) is dropped with a
    `start_dropped` warning; a known run ID starts nothing new;
  - `POST .../runs/:runId/cancel` ends a running run and its branch runs
    at once as `cancelled`, with error `cancelled`. A function already
    running for it finishes, but its transition is not committed, and the
    step queued for later (a wait, a retry) does nothing when it comes
    due. An ended run is 409 `run_ended`; a branch run is 409
    `branch_run` (cancel its parent);
  - ended runs are kept 30 days. Each run created deletes up to 100 runs
    that ended before that, with their history; a branch run goes when
    its parent has ended too;
  - `tagline-fn workflow deploy | start | runs | run | cancel | list`
    call the API.
- As built (wf-docs): the reference is
  [Workflows](../reference/workflows.md); the example is
  `functions/examples/order-flow/`, the pipeline as a workflow with a
  `choice`, a `retry` and two `catch` rules, deployed by
  `deploy.sh order-flow` and checked by `order-flow-smoke.sh`.

### Observability

- Each run is one trace; each task invocation is an invocation record
  with `trigger: workflow`, so `tagline-fn logs --trace` shows the run.
- The server logs each run's start and end. `tagline-fn workflow` gains
  `deploy`, `start`, `runs` and `run <id>`, over the API.

### Out of scope

- A `map` state over a list of items, and distributed maps over large
  data. A `parallel` with a fixed set of branches, or a run per item
  started by a task, covers the small cases.
- Waiting for an external callback (task tokens). A run can wait for a
  time; an approval flow polls a document from a task with `retry`.
- Express workflows (synchronous, in-memory); every run is durable.
- Running workflows in `tagline-fn run` or the debugger as a whole; their
  functions run there one by one.
- A visual editor.

## Consequences

- **Easier.** The order of steps, retries, fallbacks, branches, waits and
  joins are declared in one place and changed without redeploying the
  functions. Each run has a status and a history an operator can read.
  Functions do not need publish grants for each other or know their
  successor. Transitions happen once, survive restarts and use the outbox
  machinery that already retries and dead-letters.
- **Harder.** A new data model (definitions, runs, history) and a JSON
  language to validate and document. Tasks run at least once, so they must
  be idempotent. Every transition is an outbox round trip, so a workflow
  is slower than one function doing the same work. Runs and history need
  retention (prune ended runs after a configurable time, as delivered
  outbox rows are).
- **Revisit** if apps need callbacks (task tokens) for human approval, a
  `map` state, or cheaper synchronous workflows; or if transition latency
  through the outbox becomes a problem (run several transitions that need
  no function, such as `choice` and `pass`, in one transaction).

## Slices

In order ([implementation slices](../implementation/SLICES.md#workflows-adr-0016)):

1. [wf-definitions](../implementation/slices/wf-definitions/slice.md):
   the definition language, validation, versions and the definitions API.
2. [wf-runs](../implementation/slices/wf-runs/slice.md): runs, the
   `workflow:` destination, transitions in one transaction, `task`, `pass`,
   `succeed` and `fail`, the runs API.
3. [wf-control-flow](../implementation/slices/wf-control-flow/slice.md):
   `retry`, `catch`, `choice` and `wait`.
4. [wf-parallel](../implementation/slices/wf-parallel/slice.md):
   `parallel` with child runs and the join.
5. [wf-functions](../implementation/slices/wf-functions/slice.md):
   `tagline:workflow` (`start`, in transactions too), grants, cancel, the
   CLI and retention.
6. [wf-docs](../implementation/slices/wf-docs/slice.md): the reference
   page, the pipeline example as a workflow, and acceptance.
