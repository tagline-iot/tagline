# ADR-0008: Workers: managed sources feeding functions

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-13  
## Context

Tenants need background work that is not a request, a schedule or a
document change: for example, consuming an MQTT topic on a broker the tenant
runs and processing every message. Functions (ADR-0006) are short,
bounded invocations, which keeps them easy to limit, preempt and retry.

Facts the design relies on:

- Function code cannot open sockets. In process isolation (ADR-0007) the
  seccomp filter refuses socket calls, and a sandbox process is reused and
  killed by deadline. A handler that never returns fits neither.
- A message received from a broker and not yet stored is lost if the process
  holding it dies. The platform can make it durable before acknowledging it;
  a handler cannot.
- Every tenant database already has an outbox and a relay thread that runs
  `function:<name>` events on the pool with retries, backoff and a dead
  state (ADR-0003, ADR-0006).
- Brokers may be run by tenants, so the platform connects to hosts that
  tenants choose.

## Decision

We will run long-lived connections in the server, as **workers**, and feed
what they receive to ordinary functions in batches. Tenant code never holds
a connection and never runs without a deadline.

**Resource.** A worker belongs to a tenant, has a name, and has a spec:
the function it feeds, a source, and batching limits. Specs are validated
by `functions/src/worker.zig` and stored in canonical form in the control
database (`workers`, migration 6) with a revision that increases on every
change and a `paused` flag. The function must exist when the worker is
created. Unlike other asynchronous invocations, which run the version they
were queued for, a batch runs the function's active version when it is
delivered: the event shape is the platform's, and redeploying a fixed
handler must also fix the batches queued behind a failing one.

```json
{"function": "ingest",
 "source": {"type": "mqtt", "url": "mqtt://broker:1883", "topics": ["sensors/+/telemetry"],
            "qos": 1, "keepalive_s": 30, "clean_session": false},
 "batch": {"max_messages": 100, "max_wait_ms": 500, "max_bytes": 262144},
 "max_pending_batches": 100}
```

**Runner.** Each worker that is not paused has one runner thread in the
server (`src/app/workers/runner.zig`). The runner owns its source and uses
blocking I/O with short timeouts, so it notices a stop request within one
poll interval. It connects, reads messages, and reconnects with exponential
backoff (1 s up to 60 s) after any failure. Its state (`connecting`,
`running`, `throttled`, `backoff`, `stopped`), last error and counters are
in memory and served by the API. A change to a worker restarts its runner;
pausing or deleting it stops the runner.

**Durability and delivery.** A batch is flushed when it reaches
`max_messages` or `max_bytes`, or `max_wait_ms` after its first message.
A batch holding messages that await acknowledgement is also flushed once
the source is quiet for 20 ms: a broker stops sending when too many QoS 1
messages are unacknowledged (mosquitto allows 20 by default), so waiting
longer would only stall the stream. With QoS 1 a batch is therefore at most
the broker's in-flight limit; QoS 0 batches fill up to `max_messages`.
Flushing writes one outbox event to the tenant database (destination
`function:<name>`, event type `worker`, aggregate the worker name) and
commits it; only then are the batch's messages acknowledged to the source.
The relay delivers the event like any asynchronous invocation, with trigger
`worker` and this event:

```json
{"worker": "ingest", "messages": [
  {"topic": "sensors/a/telemetry", "payload": "{\"t\":21.5}", "encoding": "utf8",
   "qos": 1, "retained": false, "receivedAtMs": 1765600000000}]}
```

A payload that is not UTF-8 is sent as base64 with `"encoding": "base64"`.
Delivery is at least once: a crash between commit and acknowledgement, or a
broker redelivery, produces a duplicate, and handlers must tolerate one.
Batches of one worker may run out of order when one is retried.

**Backpressure.** Before reading more, the runner counts the worker's
outbox events that are not yet delivered or dead. At `max_pending_batches`
it stops reading (state `throttled`) and keeps the connection alive, so the
broker holds the backlog. A message larger than `max_bytes` is acknowledged
and dropped with an error log, because it could never be delivered.

**Sources.** A source implements `src/app/workers/source.zig`: connect,
next message with a timeout, acknowledge, keepalive, destroy. The service
takes a source factory, so tests use an in-memory source. MQTT 3.1.1 over
TCP (QoS 0 and 1) is the first source.

**Cron.** The `cron` source runs a function on a schedule with the same
status, pause, resume and retries as a stream:
`{"type": "cron", "schedule": "*/15 * * * *"}`. Schedules are the standard
five fields (lists, ranges, steps, month and weekday names, Vixie day
matching) or `@yearly`, `@monthly`, `@weekly`, `@daily` and `@hourly`,
evaluated in UTC; `functions/src/cron.zig` parses them, and a schedule that
can never fire is invalid. Each scheduled time is one message with an empty
payload, the expression as its topic, and `scheduledAtMs`; the batch
defaults to one message so a run is delivered at once. Times missed while
the worker is stopped, paused or throttled are not replayed: after a gap the
latest missed time fires once, then the schedule continues. A run that
outlasts the interval does not overlap the next: the tenant's relay
delivers one batch at a time. The API adds `nextRunAtMs` to a cron worker's
status. Function `schedule` triggers (`every_seconds`) remain for simple
intervals.

**API.** Under the `auth` middleware:

- `PUT /api/workers/:tenant/:name` creates or replaces a worker;
- `GET /api/workers/:tenant` and `GET /api/workers/:tenant/:name` return
  specs with live status;
- `POST /api/workers/:tenant/:name/pause` and `.../resume`;
- `POST /api/workers/:tenant/:name/rollback` returns to a stored revision
  (`{"version"?}`, by default the previous one);
- `DELETE /api/workers/:tenant/:name`.

`tagline-fn worker` wraps them.

Out of scope for this record: TLS (`mqtts://`), broker credentials and a
secret store, a per-tenant allow-list of hosts the platform may connect to,
other source types (HTTP polling, Kafka, AMQP), time zones other than UTC
for cron schedules, replaying missed cron runs, continuation jobs for long
computations, and distributing runners across several servers.

## Consequences

- Tenant code stays inside the ADR-0006/0007 model: bounded invocations,
  no sockets. Network access is code we review, not code tenants supply.
- Message loss is limited to what the broker itself loses; duplicates are
  possible and documented.
- Batches share the tenant's relay with its other asynchronous
  invocations. The relay delivers up to four lanes at once, and each function
  is a lane: a busy worker's batches run one after the other, and the
  tenant's other background work goes on beside them. (Until 2026-12 it
  delivered one invocation at a time per tenant.)
- One thread per running worker is simple but costs a stack per worker.
  Revisit with an event-loop source if a server must run thousands.
- Stopping a runner waits for its current connect attempt (at most 5 s) on
  the event-loop thread.
- Until the host allow-list exists, a worker can make the server connect to
  any address it can reach, including internal ones. Do not offer workers to
  untrusted tenants before that and broker credentials are implemented.
