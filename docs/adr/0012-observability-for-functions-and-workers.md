# ADR-0012: Observability for functions and workers

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-13  
## Context

Functions run in QuickJS (ADR-0007) for HTTP requests, schedules, outbox
events, document and stream triggers, and worker batches (MQTT and cron).
When one fails or is slow, today's tools are thin:

- **Logs go to one place.** `console.*` and `tagline:log` write to a
  per-invocation sink (64 KiB a run) that the service forwards to the
  server's daily JSON log file, `tagline-<day>.log`. Each line carries
  `tenant_id`, `function`, `version` and `invocation_id`. Every
  invocation also logs `invocation_completed` or `invocation_failed`, with
  `duration_ms`, `queue_ms`, the trigger and the failure kind. Reading any
  of it needs shell access to the server; there is no API, no CLI and no
  filter by function or by failure.
- **Errors leak, and point at the wrong line.** An uncaught exception
  becomes the outcome body, "Name: message" plus the stack. `writeResponse`
  sends that body to the HTTP caller, also for `--public` functions, so
  anyone can read a function's file names and code structure. Handlers on
  `tagline:http` are not affected, since its router turns 5xx errors into
  generic text. In the stack, errors the engine raises (a `TypeError` on
  `undefined.x`) report the function's first line, or the last `await`,
  instead of the failing line: quickjs-ng 0.11 keeps the right
  instruction position, but its line table only gets entries at calls and
  `throw`. Explicit `throw new Error()` reports the right line.
- **No path through a chain.** An HTTP function publishes an outbox event,
  which starts another function, whose document write wakes a document
  trigger, and so on. Each step has its own `invocation_id`; none records
  what caused it. The HTTP `X-Request-Id` is not in the function's log
  lines. The actor envelope has an unused `correlation_id`.
- **One number for time.** `duration_ms` cannot tell a slow handler from a
  slow `db.query`, a JWKS fetch or a 30 ms password hash.
- **Log fields are flattened.** `log.info("paid", { orderId })` becomes
  one string, so fields cannot be filtered.
- **Workers keep only their last error,** and failed batches cannot be
  inspected afterwards.
- **No way to reproduce.** The failing event is gone once the invocation
  ends. `tagline-fn run` runs a handler locally, but needs the event by
  hand.

Constraints:

- QuickJS has no inspector protocol, so attaching DevTools is not an
  option. Debugging means good records plus local replay.
- Each tenant has its own SQLite database; per-tenant data belongs there,
  and is removed with the tenant.
- Deployments may be LAN-only: everything must work without an external
  collector. An exporter is optional.
- Records must not become a store of secrets or personal data, and must
  stay bounded in rows and bytes.
- `src/lib` stays free of application policy (AGENTS.md): what is
  recorded, kept or exported is decided in `src/app`.

## Decision

We will make every function and worker invocation inspectable after the
fact through the admin API and `tagline-fn`, linked into traces, without
exposing details to public callers and without an external service.

### Errors

- A failure's text is split into `name`, `message` and `stack`
  (`splitError` in the functions runtime) wherever it is stored or logged.
  The text keeps its fixed form, "Name: message" then the `at` lines, so the
  isolated sandbox's protocol does not change.
- HTTP callers of an `auth: none` trigger get only the kind, a fixed
  message per kind and the invocation ID:
  `{"error":"exception","message":"the function failed","invocationId":"..."}`.
  Callers of admin-authenticated triggers, and `tagline-fn invoke`, still
  get the details.
- Engine errors report the failing line. We patch the vendored quickjs-ng
  at build time to record source positions for property reads, element
  reads and `return` expressions, until upstream does. A runtime test pins
  the lines.

### Structured logs

- `log.<level>(message, ..., fields)` keeps a trailing plain object, after
  at least one other argument, as JSON fields. The server log writes them
  under `attrs`. Other arguments are formatted into the message as today,
  and `console.*` is unchanged.
- `log.child(fields)` returns a logger that adds `fields` to every line.
- A manifest's `log_level` (default `info`; `tagline-fn deploy
  --log-level`) drops lower levels in the runtime, before they are
  formatted. The server's own `TAGLINE_LOG_LEVEL` still applies after it.
- A per-tenant budget of log bytes per minute protects the server log. Past
  it, lines are counted and dropped, and one `log_dropped` line says how
  many.

### Invocation records

- Each tenant database gets an `invocations` table with one row per
  invocation. A row holds:
  - the ID, function, version, trigger and attempt;
  - the trace and parent IDs;
  - start, queue and run time, and the outcome;
  - the structured error and host-call timings;
  - up to 16 KiB of log lines, oldest kept and the rest counted.
- Finished invocations are queued in memory and written in one transaction
  per scheduler tick (and before a read), so an HTTP response never waits
  for a database write. At most 1000 records wait per tenant; more are
  dropped and counted in an `invocation_records_dropped` line.
- Rows are kept for the most recent 1000 invocations per tenant and at most
  7 days, whichever is less. Both limits are configurable. Pruning runs
  with every write and with the outbox maintenance.
- Workers record each batch as an invocation with trigger `worker`, so
  `lastError` becomes a query.
- Admin API:
  - `GET /api/invocations/:tenant` filters by function, status, trigger and
    trace, newest first, paged with `before`; `after` returns newer records
    oldest first.
  - `GET /api/invocations/:tenant/:id` returns the latest attempt with its
    logs.
- CLI: `tagline-fn logs <tenant> [function] [--failed] [--trace <id>]
  [--follow]`, and `--id <invocation>` for one record. `--follow` asks for
  records `after` the last one it printed, once a second. Polling needs no
  reserved stream channel or SSE client in the CLI; a stream of records can
  be added later if a second's delay matters.

### Traces

- An HTTP request starts a trace, or joins one from a valid W3C
  `traceparent` header. The response returns the `traceparent`; its span
  ID is the first 16 hex digits of the invocation ID. The asynchronous
  endpoint joins a caller's trace the same way.
- `trace_id` and the parent invocation ID travel in the outbox envelope
  (`traceId`, `parentId`) of every event a function publishes to another
  function, so retries keep them.
- Schedule runs, worker batches, document changes and stream client events
  start a new trace. A document change does not record which invocation
  wrote it; linking it would need trace columns in the kvstore change
  feed, left for later. An envelope without a trace (queued before this
  change) starts one when it is delivered.
- They appear in every log line, in the invocation record, and in JS as
  `context.traceId` and `context.parentInvocationId`.
- The HTTP `X-Request-Id` is logged with the invocation it started.

### Host-call timings

The runtime counts and times host calls by kind: `kv`, `transactions`
(begin, commit, rollback), `documents`, `publish`, `secrets`, `keys` (JWKS
fetches), `streams` (stream tokens) and `passwords` (hashing and
verifying). Failed calls count too. These are counters, not spans, so they
cost almost nothing.

- Each record gets `hostCalls: {kind: {calls, ms}}` with the kinds that
  were called; `ms` keeps microseconds. It is in the full record, not in
  lists.
- `invocation_completed` and `invocation_failed` get `host_calls` and
  `host_ms`, the totals.
- With process isolation the child counts the calls, so the time includes
  the round trip to the supervisor, and sends the counts with the outcome.
- `tagline-fn logs --id` prints them as
  `host calls: kv 2 in 1.047 ms, passwords 1 in 139.394 ms`.

### Replay

- A function opts in with `"debug": {"capture_events": true}` in its
  manifest, or `tagline-fn deploy --capture-events`. Each event is then
  redacted and stored with its record. It is cleared after 24 hours; the
  record stays. A redacted event larger than 1 MiB is not kept.
- Redaction (`functions/src/redact.zig`) replaces values with
  `"[redacted]"`, at any depth:
  - under the `authorization`, `proxy-authorization`, `cookie` and
    `set-cookie` headers, and under `cookies`;
  - under keys that contain `password`, `token`, `secret`, `csrf` or
    `apikey` (`api_key`, `api-key`), in any case;
  - inside a string that holds a JSON object or array, such as a request
    body;
  - in `rawQueryString` parameters with those names, and in the fields
    with those names of a posted form's `body`
    (`application/x-www-form-urlencoded`).
- `GET /api/functions/:tenant/:name/versions/:version` returns a deployed
  version with its manifest and source.
- `tagline-fn replay <tenant> <invocation-id>` fetches the record and the
  version that handled it. It runs that version on this machine, with the
  record's trigger, version and trace, and with `--trace` on. Storage calls
  go to `--data <path>`, or to an empty in-memory store; never to the
  server. Secrets come from `--secret <name>=<value>`.
- `tagline-fn run --trace` prints each host call to stderr, then the totals:
  `[host] kv.get "user/al" -> null (0.130 ms)`. It shows key names and
  sizes, not values. It runs in the CLI's own process, so it cannot be
  combined with `--isolate`.

### Export (optional)

An OTLP/HTTP exporter in `src/lib` sends records as spans, and log lines as
logs, to a collector set in `TAGLINE_OTLP_ENDPOINT`. It is off by default;
the app decides what is exported.

### Out of scope

- A live debugger, breakpoints or a DevTools bridge: proposed in
  [ADR-0013](0013-debugger-for-functions-workers-and-jobs.md).
- Sampling: every invocation is recorded; the limits bound the cost.
- Metrics dashboards. Counts and percentiles can be computed from the
  records later.
- Source maps: functions are deployed as written, not bundled.

### Implementation slices

Listed in [SLICES.md](../implementation/SLICES.md#observability-adr-0012),
in dependency order:

1. [obs-safe-errors](../implementation/slices/obs-safe-errors/slice.md)
2. [obs-structured-logs](../implementation/slices/obs-structured-logs/slice.md)
3. [obs-invocation-records](../implementation/slices/obs-invocation-records/slice.md)
4. [obs-trace-context](../implementation/slices/obs-trace-context/slice.md)
5. [obs-host-timings](../implementation/slices/obs-host-timings/slice.md)
6. [obs-replay](../implementation/slices/obs-replay/slice.md)
7. [obs-otlp-export](../implementation/slices/obs-otlp-export/slice.md)
8. [obs-docs](../implementation/slices/obs-docs/slice.md)

Slices 1–6 and 8 are implemented. Slice 7, the OTLP export, is deferred
until a collector is needed. The behaviour is documented in
[Function logs, invocation records, traces and replay](../reference/functions-observability.md),
and step 9 of the [hand-testing guide](../guides/test-functions-workers-and-streams.md#10-debug-a-failing-function)
walks through it. The status stays Proposed until the owner accepts it.

## Consequences

- **Public functions stop leaking internals.** Any client that parsed the
  error message of a public function's 500 sees a fixed message instead.
  The invocation ID in the body is what to quote when reporting a bug.
- **Debugging works without server access.** `tagline-fn logs --failed`
  answers "what broke and why", and `--trace` follows one request through
  outbox events, triggers and workers.
- **Tenant databases grow.** At the default limits, records take at most
  about 1000 × (16 KiB logs + a few KiB) per tenant, about 20 MiB.
  Captured events add up to 1 MiB each while capture is on, which is why
  capture is opt-in and kept only 24 hours.
- **Each invocation writes one more row** to its tenant database. A
  benchmark, with the outbox load test as the reference, decides whether
  writes must be batched per tenant.
- **The quickjs-ng patch must be carried** until upstream records those
  positions, and re-checked on every engine upgrade. The runtime test fails
  if the lines regress.
- **Redaction is best effort.** It knows headers and common field names,
  not every secret a tenant may put in an event. The docs must say so, and
  capture stays opt-in.
- **Revisit:**
  - when records need sampling, or longer retention than the tenant
    database should hold;
  - when a tenant needs metrics alerts rather than records;
  - when quickjs-ng gains an inspector protocol.
