# Function logs, invocation records, traces and replay

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Logs](#logs)
- [Error responses](#error-responses)
- [Invocation records](#invocation-records)
- [Traces](#traces)
- [Host-call timings](#host-call-timings)
- [Replay](#replay)

</details>
<!-- docs-nav:end -->

What the server keeps about each function and worker invocation, and how to
read it: log lines, error responses, invocation records, traces, host-call
timings, and the replay of a captured event. The design is in
[ADR-0012](../adr/0012-observability-for-functions-and-workers.md).

## Logs

### tagline:log

```js
import { log } from "tagline:log";

log.info("order paid", { orderId: "o-1", amount: 5 });
const order = log.child({ orderId: "o-2" });
order.warn("payment late", { days: 2 });   // fields: {orderId: "o-2", days: 2}
```

| Call | Effect |
|---|---|
| `log.debug/info/warn/error(...args)` | One line. The arguments are joined into the message. |
| `log.<level>(...args, fields)` | A trailing plain object, after at least one other argument, becomes the line's fields. |
| `log.child(fields)` | A logger whose lines carry `fields`. A child's fields merge under the parent's; a line's own fields win. Throws `TypeError` unless `fields` is a plain object. |
| `debug`, `info`, `warn`, `error` | The same functions, exported on their own. |
| `console.log/info/debug/warn/error` | Lines without fields; an object argument is part of the message. |

- Fields over 4 KiB become `{"fields":"[too large]"}`. Fields that cannot be
  serialized (cycles, BigInt) become `{"fields":"[unserializable]"}`.
- Lines below the manifest's `log_level` are dropped before anything is
  formatted. The levels are `debug`, `info` (the default), `warn` and
  `error`; set the level with `"log_level": "warn"` or
  `tagline-fn deploy --log-level warn`.
- `tagline-fn run` prints lines to stderr as `[info] message {fields}`.
  Without `--manifest` it keeps every level.

### In the server log

Each line is a JSON line with `"scope":"function"` and `"event":"log"`:

```json
{"ts_ms":…,"level":"info","scope":"function","event":"log","message":"order paid",
 "fields":{"tenant_id":"acme","function":"pay","version":3,"invocation_id":"…",
           "trace_id":"…","attrs":{"orderId":"o-1","amount":5}}}
```

Each tenant may write 1 MiB of function log lines per minute to the server
log. Lines over the budget are dropped there, but they are still kept in
the invocation record. When logging resumes, one `log_dropped` line gives
the number dropped.

Each finished invocation adds one line with `"scope":"functions"`:

| Event | Level | Fields |
|---|---|---|
| `invocation_completed` | info | `tenant_id`, `function`, `invocation_id`, `trigger`, `trace_id`, `parent_id`, `request_id`, `duration_ms`, `queue_ms`, `host_calls`, `host_ms`, `result` |
| `invocation_failed` | warn | The same, plus `error_name`. The message is the full error with its stack. |

Fields without a value are left out.

## Error responses

A failed HTTP invocation answers `{error, message, invocationId}` and sets
the `X-Invocation-Id` header. `error` is the failure kind.

| Kind | Status | Public message |
|---|---|---|
| `invalid_input` | 400 | the request is not a valid event |
| `load_failed` | 500 | the function could not be loaded |
| `exception` | 500 | the function failed |
| `timeout` | 504 | the function timed out |
| `cpu_time` | 500 | the function used too much CPU time |
| `out_of_memory` | 500 | the function ran out of memory |
| `never_settled` | 500 | the function did not finish |
| `invalid_result` | 500 | the function returned an invalid result |
| `cancelled` | 503 | the function was cancelled; try again |
| `internal` | 500 | internal error |

Callers of a public function (`--public`, `"auth": "none"`) get the public
message. Callers of a function behind admin credentials get the error itself,
with its stack:

```json
{"error":"exception","message":"Error: the document already exists\n    at handler (orders.js:11:82)","invocationId":"6d0e…"}
```

Stack lines give the line and column of the failing expression.

## Invocation records

Every function and worker invocation leaves a record in its tenant's
database: HTTP, asynchronous, schedule, document, stream and worker
invocations, and every retry.

| Field | Meaning |
|---|---|
| `seq` | Increasing record number; a cursor for `before` and `after` |
| `id` | The invocation ID. A retry keeps it, with a higher `attempt`. |
| `function`, `version`, `trigger`, `attempt` | What ran, and why |
| `startedAtMs`, `queueMs`, `durationMs` | When it started, how long it waited for a worker, how long it ran |
| `status` | `ok` or a failure kind |
| `error` | `{name?, message, stack?}` when it failed |
| `traceId`, `parentId` | Its trace, and the invocation that started it ([Traces](#traces)) |
| `logs` | Its log lines, `[{atMs, level, message, attrs?}]` |
| `logsDropped` | Lines not kept |
| `hostCalls` | Host calls by kind ([Host-call timings](#host-call-timings)) |
| `event` | The redacted event, when the function captures events ([Replay](#replay)) |

`error.stack`, `logs`, `logsDropped`, `hostCalls` and `event` are only in
the full record (`/:id`), not in lists.

### Limits

| Limit | Value |
|---|---|
| Records kept per tenant | the newest 1000 |
| Age of a record | 7 days |
| Log lines per record | 16 KiB; the oldest lines are kept |
| Records waiting to be written | 1000 per tenant; more are dropped and counted in an `invocation_records_dropped` line |
| Age of a captured event | 24 hours; the record stays |

Records are written in batches, once per scheduler tick, and before every
read. A process that is killed loses at most one tick's records. These
limits are not configurable yet.

### API

Both endpoints need admin credentials.

| Method | Path | Answers |
|---|---|---|
| GET | `/api/invocations/:tenant` | `{tenant, invocations, before?}`, newest first |
| GET | `/api/invocations/:tenant/:id` | The latest attempt, as a full record; 404 `invocation_not_found` when it was pruned |

Query parameters of the list:

| Parameter | Meaning |
|---|---|
| `function` | One function |
| `status` | `ok`, `failed` (any failure) or one failure kind |
| `trigger` | `http` (sync and async), `schedule`, `event` (published by another function), `document`, `stream` or `worker` |
| `trace` | One trace ID |
| `limit` | 1–200; 50 by default |
| `before` | Records older than this `seq`. A full page returns `before` for the next one. |
| `after` | Records newer than this `seq`, oldest first. Use it to follow new records. |

### tagline-fn logs

```sh
tagline-fn logs <tenant> [function] [--failed | --status <status>] [--trigger <trigger>]
                [--trace <trace-id>] [--limit <n>] [--follow] [--json]
tagline-fn logs <tenant> --id <invocation-id> [--json]
```

- A list prints one line per record, oldest first:

  ```text
  2026-12-14T06:39:34.182Z  orders@1  http  exception  1ms  6d0e…  Error: the document already exists
  ```

  A retry shows its attempt after the ID (`6d0e…#2`).
- `--follow` asks for newer records once a second until it is stopped.
- `--id` prints one record with its trace, host calls, error, stack and log
  lines.
- `--json` prints the API's records, one per line.

## Traces

- An HTTP invocation, sync or async, joins the caller's trace when the
  request has a valid W3C `traceparent` header. Otherwise it starts a new
  trace.
- A sync response carries a `traceparent` whose span ID is the first 16 hex
  digits of the invocation ID. Its flags are always `01`.
- An event a function publishes to another function carries the trace ID and
  the publisher's invocation ID, so the receiving invocation, and its
  retries, belong to the same trace.
- Schedule, worker, document-change and stream-client invocations start a
  new trace.
- In a function, `context.traceId` is the trace and
  `context.parentInvocationId` the invocation that started this one, or
  `null`.

Follow one request through everything it started:

```sh
curl -u admin:admin -H 'traceparent: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' \
  -X POST "$TAGLINE_URL/fn/acme/orders" -d '{"item":"apple","qty":3}'
tagline-fn logs acme --trace 0af7651916cd43dd8448eb211c80319c
```

## Host-call timings

The runtime counts each call a function makes to the server, and times it:

| Kind | Calls |
|---|---|
| `kv` | `kv.get`, `put`, `delete`, `increment`, `scan` |
| `transactions` | begin, commit and rollback of `transaction()` |
| `documents` | `db.get`, `create`, `set`, `update`, `delete`, `query` |
| `publish` | `publish` |
| `secrets` | `secrets.get`, `secrets.require` |
| `keys` | JWKS fetches for `jwt.verify` |
| `streams` | `streamToken`, `streamSubscribers` |
| `passwords` | `hashPassword`, `verifyPassword` |

Failed calls count too. The record holds the kinds that were called, as
`"hostCalls": {"documents": {"calls": 1, "ms": 0.242}}`, with `ms` to the
microsecond. With process isolation, the time includes the round trip from
the function's process to the server.

## Replay

### Capturing events

A function's events are captured only when it opts in:

```sh
tagline-fn deploy acme orders orders.js --http --documents orders=rw --capture-events
```

or `"debug": {"capture_events": true}` in its manifest. Each event is
redacted and stored with its record for 24 hours. A redacted event larger
than 1 MiB is not kept.

Redaction replaces a value with `"[redacted]"`, at any depth, when its key:

- is `authorization`, `proxy-authorization`, `cookie`, `set-cookie` or
  `cookies`;
- contains `password`, `token`, `secret`, `csrf`, `apikey`, `api_key` or
  `api-key`, in any case (`access_token`, `clientSecret`, `_csrf`).

It also redacts inside a string that holds a JSON object or array, such as
a request body, and the fields with those names in `rawQueryString` and in
a posted form's `body` (`content-type: application/x-www-form-urlencoded`).
Redaction matches names, not values: a secret under any other name is kept.

### tagline-fn replay

```sh
tagline-fn replay <tenant> <invocation-id> [--data <path>] [--secret <name>=<value>]... [server options]
```

`replay` fetches the record and the version that handled it, then runs that
version on this machine with the captured event, the record's trigger and
trace, and `--trace` on.

- Storage calls go to `--data <path>`, a SQLite file, or to an empty
  in-memory store without it. They never reach the server. To reproduce a
  failure that depends on data, pass a copy of the tenant database:

  ```sh
  sqlite3 output/tagline-host/tenants/acme.db ".backup acme-copy.db"
  ```

- Secrets come from `--secret <name>=<value>`.
- The event is the redacted one. A function that checks a redacted value
  fails differently than it did on the server.

The version comes from
`GET /api/functions/:tenant/:name/versions/:version` (admin), which answers
`{tenant, name, version, sha256, manifest, source}`.

### tagline-fn run --trace

`--trace` prints each host call to stderr as it happens, with its arguments
and result size, then the totals:

```text
[host] db.create "orders/o-1" 38 bytes -> error AlreadyExists (0.257 ms)
[trace] ran 1.335 ms; host calls: documents 1 in 0.270 ms
```

It prints keys and sizes, not values. Sizes of KV values include a one-byte
type tag. `--trace` runs the function in the CLI's own process, so it cannot
be combined with `--isolate`.

### On the server, in a debugger

`tagline-fn debug <tenant> --invocation <id>` runs a captured event again on
the server, with the tenant's real data, under Chrome DevTools or VS Code.
Its writes go to a copy that is discarded. See
[The function debugger](functions-debugger.md).
