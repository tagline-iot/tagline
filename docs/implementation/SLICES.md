# zig-kvstore implementation slices

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Transactional outbox (ADR-003)](#transactional-outbox-adr-003)
- [htmx pages (ADR-0010)](#htmx-pages-adr-0010)
- [Observability (ADR-0012)](#observability-adr-0012)
- [Debugger (ADR-0013)](#debugger-adr-0013)
- [Document references (ADR-0014)](#document-references-adr-0014)
- [Link actions (ADR-0015)](#link-actions-adr-0015)
- [Workflows (ADR-0016)](#workflows-adr-0016)

</details>
<!-- docs-nav:end -->

These slices implement [ADR-002](../adr/0002-sqlite-kvstore.md) in dependency
order. A later slice starts only after its predecessor passes the slicer loop.

- kvstore-scaffold: Create a standalone Zig package, build files, SQLite dependency, and public exports [ADR-002 §14, S01]
- kvstore-sqlite-lifecycle: Implement SQLite open/close, pragmas, migrations, and stable error mapping [ADR-002 §5, §12, S02] (after: kvstore-scaffold)
- kvstore-crud: Implement binary-safe get, put, delete, exists, and explicit allocator ownership [ADR-002 §4, §6, S03] (after: kvstore-sqlite-lifecycle)
- kvstore-atomic-ops: Implement batches, CAS, versioning, atomic increments, rollback, and concurrency tests [ADR-002 §6, S04] (after: kvstore-crud)
- kvstore-scans-ttl: Implement bounded binary-prefix scans, cursors, expiry filtering, and cleanup [ADR-002 §8, S05] (after: kvstore-atomic-ops)
- kvstore-async-worker: Implement the bounded storage worker, ownership rules, lifecycle, and libuv completion delivery [ADR-002 §3, §6, S06] (after: kvstore-scans-ttl)
- kvstore-quickjs: Implement capability-scoped QuickJS collections, Promises, JSON/bytes conversion, and GC-safe lifecycle [ADR-002 §7, S07] (after: kvstore-async-worker)
- kvstore-isolation: Implement tenant/collection capabilities, quotas, queue-memory limits, and denial tests [ADR-002 §10, S08] (after: kvstore-quickjs)
- kvstore-recovery-benchmark: Add crash/restart and WAL recovery tests plus documented throughput and latency benchmarks [ADR-002 §16, §17, S10]

## Transactional outbox (ADR-003)

- outbox-schema-migration: Add the SQLite outbox schema, indexes, pragmas, migration, and migration/restart tests [ADR-003 Storage model, slice 1]
- outbox-transaction-api: Add same-connection transaction APIs for KV mutation plus outbox enqueue, commit/rollback, ownership, and failure-injection tests [ADR-003 Public boundary, slice 2] (after: outbox-schema-migration)
- outbox-relay-claims: Add bounded ready-batch claims, lease tokens, conditional delivery acknowledgements, and expired-lease recovery [ADR-003 Relay flow, slice 3] (after: outbox-transaction-api)
- outbox-transport-adapters: Define publish-result semantics and implement mock, MQTT, and HTTP transport adapters [ADR-003 Relay flow, slice 4] (after: outbox-relay-claims)
- outbox-libuv-relay: Add libuv wakeups and periodic scans while keeping SQLite work off the event-loop thread [ADR-003 Relay flow, slice 5] (after: outbox-transport-adapters)
- outbox-retries-operations: Add exponential backoff/jitter, dead-letter transitions/replay, retention, metrics, and backpressure limits [ADR-003 Relay flow, slice 6] (after: outbox-libuv-relay)
- outbox-quickjs-bridge: Expose authorized bounded transaction/enqueue commands to QuickJS with quotas and buffer ownership tests [ADR-003 Public boundary, slice 7] (after: outbox-transaction-api)
- outbox-fault-tests: Add crash-point, restart, duplicate-delivery, stale-worker, and idempotency fault tests [ADR-003 Decision/Acceptance criteria, slice 8] (after: outbox-retries-operations)
- outbox-load-tests: Benchmark queue depth, writer contention, delivery rate, latency, and multi-tenant fairness [ADR-003 Consequences/Acceptance criteria, slice 9] (after: outbox-fault-tests)

## htmx pages (ADR-0010)

- htmx-assets: Vendor pinned htmx 2 with its sse and ws extensions and serve them from the server at `/_tagline/htmx/<version>/<file>` with immutable caching [ADR-0010 Assets, slice 1]
- htmx-html-safety: Make `tagline:html` treat htmx URL and code attributes safely, add `hx()`, and add the htmx page shell to `page()` [ADR-0010 Page shell, Escaping, slice 2] (after: htmx-assets)
- htmx-module: Add `tagline:htmx` (`htmx()` middleware, `res.hx` headers, redirect and error handling, `render`) and `req.prefix`/`req.url()` in `tagline:http` [ADR-0010 tagline:htmx, slice 3] (after: htmx-html-safety)
- htmx-csrf: Add `csrf()` with Origin/Sec-Fetch-Site checks and signed double-submit tokens, wired into `page()` and `csrfField()` [ADR-0010 CSRF, slice 4] (after: htmx-module)
- htmx-live-updates: Let functions mint stream tokens with `streamToken()` and prove htmx SSE and WebSocket swaps against the stream hub [ADR-0010 Live updates, slice 5] (after: htmx-module)
- htmx-example-docs: Add an end-to-end htmx example function, deploy script case, `functions-htmx` reference page, and cross-links; move ADR-0010 to Accepted [ADR-0010 Consequences, slice 6] (after: htmx-csrf, htmx-live-updates)

## Observability (ADR-0012)

- obs-safe-errors: Stop sending exception details to callers of public HTTP functions, give failures a structured error, and make engine errors report the failing line. [ADR-0012 Errors, slice 1]
- obs-structured-logs: Keep log fields as JSON, add `log.child()`, a per-function `logLevel`, and a per-tenant log budget. [ADR-0012 Structured logs, slice 2] (after: obs-safe-errors)
- obs-invocation-records: Record every function and worker invocation in its tenant database, and read the records through the admin API and `tagline-fn logs`. [ADR-0012 Invocation records, slice 3] (after: obs-structured-logs)
- obs-trace-context: Link invocations into traces: W3C `traceparent` on HTTP, trace and parent IDs through outbox events, triggers and workers. [ADR-0012 Traces, slice 4] (after: obs-invocation-records)
- obs-host-timings: Count and time host calls by kind and store them with each invocation. [ADR-0012 Host-call timings, slice 5] (after: obs-invocation-records)
- obs-replay: Opt-in event capture with redaction, `tagline-fn replay`, and `tagline-fn run --trace`. [ADR-0012 Replay, slice 6] (after: obs-invocation-records)
- obs-otlp-export: Optional OTLP/HTTP export of records as spans and log lines as logs. [ADR-0012 Export, slice 7] (after: obs-trace-context)
- obs-docs: Reference page and guide for logs, records, traces and replay; propose ADR-0012 for acceptance. [ADR-0012 Consequences, slice 8] (after: obs-replay)

## Debugger (ADR-0013)

- dbg-engine-hooks: Carry quickjs-ng PR #1421 as patches on v0.18.0 and expose its trace, stack, variable and frame-eval API to Zig. [ADR-0013 Engine hooks, slice 1]
- dbg-core: Port QuickJS-Debugger's session and CDP handler to Zig over a channel interface. [ADR-0013 Debugger core in Zig, slice 2] (after: dbg-engine-hooks)
- dbg-runs: Run a debug target on the server against an in-memory snapshot of the tenant data, on a dedicated thread or confined child, with time limits that stop while paused. [ADR-0013 Debug runs, slice 3] (after: dbg-core)
- dbg-sessions: Debug sessions per tenant: admin API, one-connection tokens, WebSocket bridge and limits. [ADR-0013 Sessions and access, slice 4] (after: dbg-runs)
- dbg-cli: `tagline-fn debug` prints the DevTools URL and a VS Code attach entry. [ADR-0013 Sessions and access, slice 5] (after: dbg-sessions)
- dbg-docs: Reference page and guide step for the debugger; propose ADR-0013 for acceptance. [ADR-0013 Consequences, slice 6] (after: dbg-cli)

## Document references (ADR-0014)

- doc-refs-get-many: Read many documents by id in one call: `getMany` in the store, `db.getMany` in functions, `POST /api/batch-get/:tenant/:collection`. [ADR-0014 Batch get, slice 1]
- doc-refs-include: `include` on `get` and `query` returns referenced documents beside the page, in one host call and one snapshot, with grant checks per collection. [ADR-0014 Include, slice 2] (after: doc-refs-get-many)
- doc-refs-links: Declared links between collections and `onDelete: restrict`, enforced in the store's write path. [ADR-0014 Declared links and delete protection, slice 3] (after: doc-refs-include)
- doc-refs-docs: Reference page, example with related collections, and the extended-reference trigger pattern; propose ADR-0014 for acceptance. [ADR-0014 Consequences, slice 4] (after: doc-refs-links)

## Link actions (ADR-0015)

- link-actions-store: The `nullify` and `cascade` rules in kvstore: schema migration, the conflict check against `restrict`, the outbox event a delete enqueues, and one bounded batch. [ADR-0015 Declaring, On delete and The batches, slice 1] (after: doc-refs-docs)
- link-actions-relay: The tenant runtime runs the batches from the outbox; HTTP and functions accept the rules. [ADR-0015 The batches, slice 2] (after: link-actions-store)
- link-actions-docs: Reference page and example for the delete rules; propose ADR-0015 for acceptance. [ADR-0015 Consequences, slice 3] (after: link-actions-relay)

## Workflows (ADR-0016)

- wf-definitions: The workflow definition language, its validation, versions in the control database, and the definitions API. [ADR-0016 Definitions, slice 1]
- wf-runs: Runs in the tenant database, the `workflow:` outbox destination, one transition per transaction, `task`, `pass`, `succeed`, `fail`, and the runs API. [ADR-0016 Runs and Execution, slice 2] (after: wf-definitions)
- wf-control-flow: `retry`, `catch`, `choice` and `wait`. [ADR-0016 Execution, slice 3] (after: wf-runs)
- wf-parallel: `parallel` with child runs and the join. [ADR-0016 Execution, slice 4] (after: wf-control-flow)
- wf-functions: `tagline:workflow` (`start`), the grant, cancel, the CLI and run retention. [ADR-0016 Runs and Observability, slice 5] (after: wf-parallel)
- wf-docs: Reference page, the pipeline example as a workflow, and acceptance. [ADR-0016 Consequences, slice 6] (after: wf-functions)
