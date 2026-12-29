# ADR-0006: Functions runtime: Lambda-style handlers on QuickJS and SQLite

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Context](#context)
- [Decision](#decision)
- [Alternatives considered](#alternatives-considered)
- [Consequences](#consequences)
- [Implementation plan](#implementation-plan)
- [Implementation status](#implementation-status)
- [Acceptance criteria](#acceptance-criteria)
- [Open questions](#open-questions)

</details>
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-12  
**Scope:** Self-hosted function execution for web, edge, and IoT workloads

## Context

Tagline is becoming a single-binary backend that combines a Firebase-style
data layer with Lambda-style functions. Data lives in SQLite; user code runs
in QuickJS. It targets Linux x86-64 and ARM64, including Raspberry Pi 4,
without Node.js or Kubernetes. It integrates with the separate OCaml LoRaWAN
network server over MQTT and HTTP rather than replacing it.

Much of the runtime already exists in this repository:

| Need | What exists |
|---|---|
| Pinned toolchain | Zig 0.17.1, QuickJS-NG 0.18.0, libuv 1.53.0, SQLite 3.53.4, all fetched by hash in `build.zig.zon` files |
| SQLite layer | The `dbstore` package: one SQLite build, checked `Connection`/`Statement`, the lockable `Db` |
| Durable state | `kvstore` (ADR-0002): binary KV, CAS, counters, expiry, typed records, async worker |
| Durable delivery | Transactional outbox and relay (ADR-0003): leases, fencing tokens, backoff, dead letters, HTTP and MQTT-over-TLS transports |
| Documents and change feed | Proposed in ADR-0005 |
| JS engine | `quickjs` package: `OwnedRuntime` with memory, stack, and thread-CPU limits; capability-scoped KV collections (Promise-based) and synchronous transactions with `enqueue` |
| HTTP ingress | libuv HTTP server with router, middleware, OpenAPI; authentication is HTTP Basic for one admin user |
| Threads | ZeroMQ-backed actor system: one thread and inbox per actor |
| Tenancy | `tenants` table with a per-tenant `database_path` |

Facts the design relies on:

- QuickJS is compiled without `quickjs-libc`, so its `std` and `os` modules
  do not exist in this build. Scripts see only what the host installs.
- The CPU budget in `OwnedRuntime` uses the calling thread's CPU clock, so a
  runtime must be armed and run on the thread that executes it.
- kvstore's `CompletionQueue` hands async results from its SQLite worker to
  an owner thread, which resolves the Promises.
- The existing MQTT code only publishes. Nothing in the repository
  subscribes to MQTT.
- A kvstore `Transaction` must not be held across an `await` (ADR-0003).

## Decision

We will add a **functions runtime** to tagline: user-defined ES-module
handlers that run in QuickJS in response to HTTP requests, MQTT messages,
schedules, and document changes. Handlers read and write tenant data through
capability-scoped host modules. The handler contract is inspired by AWS
Lambda; we do not promise AWS or Node.js compatibility.

### Architecture

```mermaid
flowchart TD
    HTTP[HTTP trigger] --> D[Dispatcher]
    MQTT[MQTT subscriber] --> Q
    TIMER[Schedule] --> Q
    FEED[Change feed ADR-0005] --> Q
    Q[(Invocation outbox, tenant DB)] --> R[Relay]
    R --> D
    D --> W[Worker actors]
    W --> J[QuickJS runtime per invocation]
    J --> H[tagline: host modules]
    H --> T[(Tenant SQLite: kv, documents, outbox)]
    REG[(Function registry, control DB)] --> D
```

- **Two kinds of database.** The control database (today's app database)
  holds users, tenants, the function registry, and function bundles. Each
  tenant's database holds its KV, documents, change feed, and outbox
  (ADR-0002 default of one file per tenant).
- **Workers are actors.** A fixed pool of worker actors, each on its own
  thread, owns everything JavaScript-related on that thread: QuickJS
  runtimes, a kvstore `CompletionQueue`, and a libuv loop for timers and
  outbound I/O. No JS value, runtime, or completion queue crosses threads.
- **Fresh runtime per invocation** for the MVP. Warm reuse comes only after
  benchmarks and a defined state-reset rule.
- **Bounded everywhere.** The dispatcher rejects work when the worker
  inboxes, per-function concurrency, or per-tenant concurrency are full.

### Function contract

```javascript
import { kv, db } from "tagline:data";

export async function handler(event, context) {
    const count = await kv.increment("hello-count", 1);
    return { statusCode: 200, body: { message: `Hello ${event.name}`, count } };
}
```

- The runtime loads the bundle as an ES module, resolves the export named in
  the manifest, passes JSON input and a context object, awaits the result,
  and serializes it as JSON.
- `context` holds `invocationId`, `functionName`, `version`, `tenant`,
  `deadlineMs`, `attempt`, the trigger type, and the caller's identity when
  one is authenticated.
- HTTP triggers map `{ statusCode, headers, cookies, body, isBase64Encoded }`
  to a response: `cookies` is a list of `Set-Cookie` values, a `body` that
  is not a string is sent as JSON, and a base64 `body` is decoded when
  `isBase64Encoded` is true. Other triggers may return any JSON value; it is
  recorded, not delivered.

### Triggers and delivery

| Trigger | Semantics |
|---|---|
| `http` | Synchronous. `POST /fn/:tenant/:name` through the existing router and middleware; with `"event": "request"`, any method on `/fn/:tenant/:name` and its sub-paths. Returns the result or an explicit error; no retry. |
| `mqtt` | At least once. A new libuv MQTT subscriber writes the message into the invocation outbox, then sends the QoS 1 acknowledgement after commit. |
| `schedule` | At least once. A scheduler enqueues one invocation per due slot. |
| `document` | At least once. A change-feed consumer (ADR-0005) with a durable cursor enqueues an invocation for each matching change. |

Asynchronous invocations **reuse the transactional outbox** instead of adding
a second queue. An invocation is an outbox event whose destination is
`function:<name>` and whose payload holds the trigger event and the function
version resolved at enqueue time. A new `function` transport, beside the HTTP
and MQTT transports, hands the event to the dispatcher and maps the outcome:
success → acknowledged, timeout or uncaught error → retryable, invalid input
or a missing version → permanent. The relay already provides leases,
fencing, bounded exponential backoff, dead-lettering, and metrics. Handlers
must tolerate duplicates; `context.invocationId` is stable across retries.

### Host modules

Imports resolve only to `tagline:` host modules and to files inside the
deployed bundle. Bytecode from a bundle is never loaded. The server compiles
a deployed function's modules itself and keeps the bytecode in memory
(`functions/src/module_cache.zig`, at most 64 MiB, least recently used out
first), found again by the full source, so a function that runs often is not
compiled for each invocation. The runtime's own
built-in JavaScript modules (listed in `functions/build.zig`) are compiled
to bytecode when the runtime is built (`functions/tools/compile_modules.zig`), and are read from
that bytecode at import time. Their source is kept as a fallback.

| Module | Backed by |
|---|---|
| `tagline:data` | `kv` (existing collection binding), `db` (documents, ADR-0005), and `transaction()` |
| `tagline:events` | `publish(destination, type, payload)`: enqueues an outbox event; destinations come from the manifest. `streamToken(channels, { ttlSeconds, send })`: a stream token for channels the function may publish to, for its pages (ADR-0010). `streamSubscribers(channel)`: how many streams are open on the channels it may publish to (ADR-0009); see [the reference](../reference/functions-htmx.md#live-updates) |
| `tagline:log` | Structured logging tagged with the invocation ID |
| `tagline:http` | An Express-style `Router` for HTTP functions, written in JavaScript (`functions/src/js/http.js`, compiled into the runtime; see [the reference](../reference/functions-http-router.md)). Restricted outbound `fetch` will be added here (later; see below) |
| `tagline:secrets` | Tenant secrets stored on the server (`/api/secrets`, `tagline-fn secret`) and granted by name in the manifest; see [the reference](../reference/functions-crypto-and-secrets.md) |
| `tagline:crypto` | Random values, hashes, HMAC, Argon2id passwords and JSON Web Tokens. Key sets for `jwt.verify` are fetched and cached by the server, from URLs granted in the manifest (`jwks`), because the sandbox has no network |
| `tagline:underscore` | [Underscore.js](https://underscorejs.org), vendored unchanged (MIT) and compiled into the runtime; see [the reference](../reference/functions-underscore.md) |
| `tagline:html` | HTML from template literals, escaped by default, with components, `attrs` and `page`; see [the reference](../reference/functions-html.md) |
| `tagline:htmx` | htmx-aware requests and responses: `req.htmx`, `res.hx` headers, redirects and errors for htmx requests, and `render` for a page or a fragment (ADR-0010); see [the reference](../reference/functions-htmx.md) |
| `tagline:redux` | The Redux pattern: Redux and Redux Toolkit APIs, state machines, and entity stores that keep a state per id in documents or KV and dispatch in one transaction; see [the reference](../reference/functions-redux.md) |
| `tagline:mustache`, `tagline:marked` | [mustache.js](https://github.com/janl/mustache.js) and [marked](https://marked.js.org), vendored unchanged (MIT); see [the reference](../reference/functions-mustache-and-marked.md) |

**Transactions are synchronous by design.** `transaction(fn)` runs `fn`
synchronously with a transaction object that offers KV, document, and
`publish` operations. The host commits when `fn` returns and rolls back if it
throws. If `fn` returns a Promise, the host rolls back and throws, because a
SQLite write transaction must never stay open across an `await`.

Every operation is checked against the function's grants and the tenant
bound to the invocation; scripts never choose their tenant or an outbox
destination directly (the same rule as the existing QuickJS bindings).


### Bundles

A function may be split into files: its entry (the file deployed as the
function) imports the others with relative paths, `import { view } from
"./lib/view.js"` or `"../shared/auth.js"`. Imports of packages are not
resolved.

- `tagline-fn deploy` (and `tagline-fn run`) compiles the entry, without
  running it, and follows its static imports through the files on disk
  (`functions/src/bundle.zig`). A file that imports nothing local deploys as
  before. A missing file, a syntax error, a package import or an unknown
  `tagline:` module fails the deploy, as `file:line:column: error: ...`.
  `tagline-fn check <file>` does only this, without deploying.
- The deploy request then carries `entry` (`./todo.js`) and `modules`, the
  other files by path relative to the entry's directory (`./lib/view.js`,
  `../shared/auth.js`). The server stores the files as one bundle: a marker
  that is never valid JavaScript, then the files as JSON in path order. The
  bundle is what is content-addressed, limited to 1 MiB, and handed to
  workers and sandbox processes, so nothing between deploy and runtime
  changes.
- The runtime evaluates the entry and compiles each other file as its own
  ES module when it is first imported. Imports resolve as in a browser,
  relative to the importing file; one that leaves the bundle fails to load.
  Each file is evaluated once per invocation, so module state is shared
  within it, as in a single file. The bytecode is shared between invocations,
  the state never is.
- Stack traces name the file (`./lib/view.js:12`). A debug session shows
  each file at its place next to the client's entry file (`sourceUrl`,
  ADR-0013), so breakpoints apply in every file.
- `GET .../versions/:version` returns the entry's `source`, with `entry`
  and `modules` for a bundle; `tagline-fn replay` rebuilds the bundle from
  them.
- At most 256 files of at most 512-byte paths. Dynamic `import()` of a local
  file works only for files that are also imported statically, since only
  those are collected.
### Limits

- `OwnedRuntime.Limits`: memory (heap), stack, and CPU time per execution
  step, from the manifest.
- A wall-clock deadline per invocation, enforced by the worker's libuv timer.
  When it fires, the worker cancels outstanding host operations, arms an
  immediate interrupt, and rejects the invocation as timed out. CPU time
  alone is not enough: a handler can wait on I/O indefinitely.
- Bounds on pending jobs, outstanding host operations, input size, output
  size, events published per invocation, and KV/document quotas.
- The QuickJS heap limit does not cover native allocations; host operations
  keep their own byte budgets (as the QuickJS collection binding does today).
- Teardown: outstanding async operations are cancelled or detached before
  the runtime is freed. A late completion finds its invocation gone and
  releases its result without touching JS values.

### Manifest and versions

```yaml
name: temperature-alert
entrypoint: handler.js
handler: handler
limits:
  memory_mb: 16
  cpu_ms: 100
  timeout_ms: 5000
  concurrency: 4
triggers:
  - type: mqtt
    topic: devices/+/telemetry
  - type: document
    collection: devices
    ops: [update]
grants:
  kv: { read: true, write: true }
  documents: { devices: [read, write], alerts: [write] }
  publish: [alerts-webhook]
  http: false
```

Deploying validates the manifest, stores the bundle in the control database
as an immutable, content-addressed blob (bounded size), and records a new
version. A function's active version is a pointer that changes atomically.
Asynchronous invocations keep the version they were enqueued with.

### Security model

The MVP accepts only **trusted function authors**. Separate QuickJS runtimes
give heap separation, not a boundary against hostile code. Before running
untrusted or multi-tenant code, execution moves into sandboxed worker
processes (namespaces, seccomp, cgroups, no ambient filesystem or network),
with the supervisor outside the sandbox and allowed to kill stuck workers.
That change gets its own ADR and independent review.

Management and invocation APIs require authentication. Today that is a single
admin over HTTP Basic, which is enough for the MVP. End-user identity in
`context` and per-document security rules belong to the auth and rules ADRs.
Logs never include payloads or secrets by default.

### Observability

Per invocation: ID, function, version, tenant, trigger, queue latency,
duration, CPU time, result, and any limit hit. Counters for success, failure,
timeout, retry, dead letter, rejection, and queue depth, reusing the relay's
metrics for asynchronous invocations.

### Out of scope for the MVP

Outbound `fetch`, secrets, untrusted multi-tenancy, warm runtime reuse, npm
compatibility (pure-JS dependencies may be bundled offline), WebAssembly, and
end-user authentication.

## Alternatives considered

| Alternative | Why not |
|---|---|
| A separate invocation queue | The outbox already has leases, fencing, backoff, and dead letters; a second queue would duplicate them and could not commit atomically with the triggering write |
| Node.js subprocesses | Larger footprint and a much broader API surface to restrict |
| V8 isolates | Faster JavaScript, but heavy to embed and cross-compile for ARM64 |
| WebAssembly | Stronger sandbox; worth revisiting for untrusted code, but a different authoring model |
| Running functions in the OCaml stack | Keeps one language, but the data layer (kvstore, outbox, QuickJS bindings) already lives here |

## Consequences

- **Easier.** A write, its outbox events, and the function invocations it
  triggers commit together. One binary and SQLite files are the whole
  deployment. Existing tested pieces (limits, collections, outbox relay,
  actors) carry most of the load.
- **Harder.** Tagline now owns a module loader, per-worker event loops,
  Promise and cancellation lifecycles, manifest validation, and an MQTT
  subscriber. Fresh runtimes per invocation cost startup time.
- **Unproven.** Latency, memory footprint, and throughput, especially on
  Raspberry Pi 4, are hypotheses until measured.

## Implementation plan

1. `tagline-fn run handler.js '{"name":"World"}'`: load an ES module, call the
   handler, await it, print JSON or the exception. Uses `OwnedRuntime`.
2. Worker actors with per-thread runtime ownership, wall-clock deadlines, and
   cancellation; `tagline:data` KV and `transaction()` on a tenant database.
3. Function registry and bundle storage in the control database; deploy API;
   `POST /fn/:tenant/:name`.
4. `function` outbox transport and schedule trigger.
5. Document collections and change feed (ADR-0005), then the `document`
   trigger.
6. MQTT subscriber and the `mqtt` trigger.
7. Metrics, recovery tests, benchmarks.
8. Process isolation, before any untrusted tenant.

## Implementation status

Steps 1–5 and 8 are implemented. The `functions/` package holds the
runtime, the worker pool, the manifest parser, the sandbox and the
`tagline-fn` CLI. The application
side is `src/app/functions/`, the functions repository and handler, and
migration 5. Where the build differs from the decision above:

| Decision text | As built | Why |
|---|---|---|
| Workers are actors, each with a libuv loop | `functions.Pool`: plain threads behind a bounded queue, each owning its QuickJS runtimes and a cache of open tenant stores | Invocations need no inbox fan-out or loop yet; an actor wrapper can be added without changing scripts |
| Async host operations through `CompletionQueue` | Storage runs synchronously on the worker thread; `kv` still returns Promises | Removes the cross-thread completion and teardown cases; scripts are unaffected if storage moves off-thread |
| Deadline enforced by a libuv timer | Wall-clock deadline checked by the QuickJS interrupt handler, with the CPU budget | Without outstanding async I/O, an interrupt is enough to end any invocation |
| YAML manifest | Strict JSON, unknown fields rejected; `mqtt` triggers are rejected as unsupported | No YAML parser in the tree |
| Imports from inside the bundle | A function is one file, or a bundle of its entry and the local files it imports ([Bundles](#bundles)); packages are not resolved | Splitting a function into files needs no build tool, and each file stays its own module for stack traces and the debugger |
| `db` in `tagline:data` | `db.get/getMany/create/set/update/delete/query`, async like `kv` (`getMany`: [ADR-0014](0014-document-references-between-collections.md#batch-get); `include` on `get` and `query` resolves references: [ADR-0014](0014-document-references-between-collections.md#include)); inside `transaction()` the tx object has `tx.db` with synchronous calls. Errors carry `.code` (`not-found`, `already-exists`, `conflict`, `permission-denied`, `invalid-argument`, `resource-exhausted`, `failed-precondition`) | Firebase-like ergonomics; one transaction covers KV, documents and `publish` |
| Process isolation in its own ADR | ADR-0007: `TAGLINE_FUNCTION_ISOLATION=process` runs each worker's invocations in a confined, tenant-bound child process | Thread mode stays the default for trusted code |

Behavior worth knowing:

- **HTTP.** `PUT /api/functions/:tenant/:name` takes `{manifest, source}`,
  stores the bundle (max 1 MiB, content-addressed), creates the next
  version and moves the active pointer. The tenant is created on first
  deploy, with its database at `<db dir>/tenants/<tenant>.db`.
  `POST /fn/:tenant/:name` answers through a deferred response: the router
  returns, the worker completes, and the loop thread writes the response.
  The HTTP idle timer does not close a connection with a response
  pending. `POST /fn/:tenant/:name/async` returns 202 with the invocation ID.
- **Rollback and removal.** `POST /api/functions/:tenant/:name/rollback`
  moves the active pointer to `{"version"?}`, by default the previous
  version; the next deploy still gets a new number. `DELETE
  /api/functions/:tenant/:name` removes the function and its versions, and
  answers 409 while a worker or a workflow's current version runs it. The
  manifest's optional `description` is shown in platform admin.
- **Failure mapping.** Invalid input gives 400; timeout and CPU time give 504;
  a full queue or busy tenant or function gives 503 with `Retry-After`;
  everything else gives 500. Every response carries `X-Invocation-Id`.
- **Outbox.** Each tenant database has its own outbox and relay. The relay
  transport sends `function:` destinations to the pool and everything else
  to the MQTT publisher. Publishing to `function:<name>` pins the target's
  active version at enqueue time, so redeploying does not change events
  already queued. Failures are retryable unless the kind is invalid input,
  load failure or invalid result.
- **Schedules.** The scheduler enqueues one event per due slot, with the
  deterministic ID `schedule:<name>:<every>:<slot>`, so a slot runs once
  even across redeploys and restarts. Missed slots are not replayed.
- **Documents.** Grants are per collection:
  `"grants": {"documents": {"orders": ["read", "write"], "*": ["read"]}}`
  (at most 32 entries). A `document` trigger is
  `{"type": "document", "collection": "orders" | "*", "ops": ["create", "update", "delete"]}`
  (`ops` defaults to all three). A trigger on one collection may narrow it
  to one document with `"id": "global"` or to ids starting with
  `"id_prefix": "sensor-"` (not both); filtered-out changes enqueue
  nothing. From the CLI: `--on settings/global:update`,
  `--on 'devices/sensor-*'`. Each such function is a change-feed
  consumer with cursor `fn:<name>`. It starts at the feed's head when the
  trigger is first seen, so earlier changes are not replayed. It enqueues
  one outbox event per matching change with the ID `change:<name>:<seq>`,
  so a crash between enqueue and cursor update enqueues nothing twice. The
  event is `{collection, id, op, seq, version, data, committedAtMs}`, with
  `data` the post-image or null for a delete, and `context.trigger` is
  `document`. Changes are picked up immediately after a write through the
  data API and on every scheduler tick (1 s) for writes made by functions.
  The same tick prunes the feed every minute, with the ADR-0005 retention
  defaults, and runs `PRAGMA optimize` hourly. A consumer that falls behind
  the hard retention limit is logged and resumes at the head.
- **HTTP requests.** `{"type": "http"}` takes two options. `"event"` is
  `"body"` (the default: the JSON body of `POST /fn/:tenant/:name` is the
  event; other methods give 405 and sub-paths 404) or `"request"`: any
  method on `/fn/:tenant/:name` and `/fn/:tenant/:name/<path>` reaches
  the function, and the event is
  `{method, path, rawPath, rawQueryString, query, headers, cookies, body, isBase64Encoded, requestContext: {requestId, sourceIp, userAgent, timeEpochMs}}`
  (`src/app/functions/http_event.zig`), shaped like an API Gateway HTTP
  event. `path` is the sub-path, `/` for none. Header names are lowercase
  and repeated headers are joined. `cookies` is parsed from `Cookie`, which
  is not repeated in `headers`. A body that is not UTF-8 is base64, and the
  whole event is limited to 1 MiB (413). `"auth"` is `"admin"` (the default:
  the admin credentials, which the function never sees; `Authorization` is
  left out of `headers`) or `"none"`: anyone may call, and the function
  authenticates the caller itself. The concurrency limit (503 when busy) is
  the only protection a public function has. `sourceIp` is the peer, or the
  last `X-Forwarded-For` hop with `TAGLINE_TRUSTED_REVERSE_PROXY`.
  `POST /fn/:tenant/:name/async` always needs the admin credentials, so the
  sub-path `async` is not routed to the function for `POST`. From the CLI:
  `--request` and `--public`.
- **Data API.** `GET/PUT/PATCH/DELETE /api/data/:tenant/:collection/:id`
  (ETag = version, `If-Match` for compare-and-swap, `If-Match: 0` on PUT =
  create only), `POST /api/data/:tenant/:collection` (generated id),
  `POST /api/query/:tenant/:collection`,
  `POST /api/batch-get/:tenant/:collection` (`{"ids": [...]}`, at most 100),
  with `include` in the query and batch-get bodies and
  `?include=field:collection,...` on `GET` (ADR-0014),
  `GET /api/changes/:tenant?after=&limit=`, and
  `GET /api/indexes/:tenant/:collection` with
  `PUT/DELETE /api/indexes/:tenant/:collection/:field`, and
  `GET /api/links/:tenant/:collection` with
  `PUT/DELETE /api/links/:tenant/:collection/:field` (ADR-0014), and
  `GET /api/link-actions/:tenant` with
  `POST /api/link-actions/:tenant/requeue` (ADR-0015). Writes create a
  missing tenant; a change feed position older than retention gives 410.
  Documents written over HTTP are limited to 256 KiB, the same as from
  functions, so every change fits in an event.
- **Configuration.** `TAGLINE_FUNCTION_WORKERS` (default 2, range 1–64),
  `TAGLINE_FUNCTION_ISOLATION` (`thread` or `process`),
  `TAGLINE_FUNCTION_NAMESPACES` (`disabled`, `optional` or `required`) and
  `TAGLINE_FUNCTION_TENANT_LIMIT` (default 16): the HTTP invocations a tenant
  may have running or waiting; more are answered with 503 and `Retry-After`.
- **Background delivery.** A tenant's relay serves up to four lanes at once,
  in order within each: one for all streams, one per workflow run, one per
  function. An event that finds the pool busy is put off and does not use up
  a delivery attempt. When a tenant's store opens, the leases of the process
  before are given back, so work it had begun runs again at once.

Known gaps: a function triggered by a collection it also writes re-triggers
itself, and nothing detects the loop; tenant outboxes have no
retention sweep; a duplicate schedule slot is detected through a generic
step failure rather than a typed constraint error; and the server has no
signal handling, so shutdown only runs on a normal exit.

## Acceptance criteria

- One executable runs synchronous and asynchronous handlers on Linux x86-64
  and ARM64.
- Infinite loops, excessive allocation, deep recursion, and never-settling
  Promises end within the configured limits, and the worker stays usable.
- Concurrent invocations share no JS state; a completion arriving after its
  runtime is destroyed is released safely.
- Imports outside `tagline:` modules and the bundle, and operations outside
  the grants, are rejected.
- A transaction callback that returns a Promise is rolled back.
- Asynchronous invocations survive a restart and retry with their original
  version and invocation ID.
- Benchmarks report cold-invocation latency, RSS, and throughput on
  Raspberry Pi 4 and x86-64.

## Open questions

- MQTT subscriber: write a small MQTT 3.1.1 client on libuv, or link an
  existing C client?
- How many worker actors per core, and how per-tenant concurrency is shared
  between them.
- Does warm runtime reuse pay off for the target workloads?
- Bundle format: answered by [Bundles](#bundles), local files only. Should
  `tagline-fn deploy` also resolve packages (`node_modules`), or is
  bundling them offline enough?
