# Trace context over Thrift

Thrift Binary has no headers, so W3C Trace Context
([Level 1](https://www.w3.org/TR/trace-context/)) travels in the request
context struct that every method already takes as its first argument
(ADR-0008, `tasks/observability-tracing.md`).

| Struct | Field | Type |
|---|---|---|
| `common.RequestContext` (v1) | `5: traceparent` | `optional string` |
| `common.RequestContext` (v1) | `6: tracestate` | `optional string` |
| `join.RequestContext` (internal) | `2: traceparent` | `optional string` |
| `join.RequestContext` (internal) | `3: tracestate` | `optional string` |

## Server behavior

- The metadata is advisory. An absent, malformed or unsupported
  `traceparent` (wrong length or case, version `ff`, all-zero IDs) is
  ignored and never fails the request. The server then starts a new trace.
- `tracestate` is read only with a valid `traceparent`. An invalid value
  (bad grammar, duplicate keys, more than 32 members or more than 512 bytes)
  is discarded on its own.
- Only the sampled flag of `trace-flags` is kept. Spans continue the
  caller's sampling decision.
- Every public RPC whose context validates runs in an `rpc.request` span
  (log source `lns.rpc.request`) whose parent is the client's
  `traceparent`. Authentication and declared errors complete it as
  `rejected`. Internal errors and deadline overruns complete it as
  `exception`. Handlers receive that span as `authorized.trace`. Inside it,
  every storage job is a `storage.read` or `storage.write` span. Every
  DeviceService commissioning call to `lns-join` is a `join.commission`
  span, sent on as `ctx.traceparent` and continued by a `join.service` span
  in `lns-join`. The key lookup during authentication has no span of its
  own: it is part of `rpc.request`.
- The LNS sends the `join.exchange` span to `lns-join`, where
  `handleJoinRequest` runs in a `join.handle` child span. Both processes log
  spans as JSON at debug level (`-v -v`), so a join can be followed across
  the two logs by `trace_id`.
- Trace metadata is never placed in a PHYPayload. Baggage is not
  propagated. Never put credentials or personal data in `tracestate`.

## Compatibility

Both fields use new optional field IDs. Older clients do not send them, and
older servers skip unknown fields, so the change is wire compatible in both
directions.

- **Python:** the generated `RequestContext` constructor takes keyword
  arguments, so existing code is unaffected.
- **Java:** existing setters and the `Options` constructors are unchanged.
- **Clojure:** callers use the Java SDK through interop and are unaffected.
- **OCaml:** generated records gained two fields. Record literals must add
  `traceparent = None; tracestate = None`, which makes this a source change
  for OCaml code that builds contexts directly.

`test/lns_rpc/mapping_test.ml`, `test/sdk_python/test_client.py` and
`TraceContextAcceptance.java` pin the same golden Thrift Binary encoding of a
traced context, so the OCaml, Python and Java codecs agree byte for byte.

## Client SDKs

The SDKs do not depend on a tracing library. Each client takes a provider
that returns the current span's headers. It is called once per request
attempt, including retries. A provider that raises or returns invalid data
sends no trace metadata and never fails the request.

- **Python:** `Client.connect(..., trace_context=provider)` (also
  `Client(...)` and `ClientPool.connect`). The provider returns
  `(traceparent, tracestate)` or `None`; see `tagline.context.TraceProvider`.
  An explicit `RequestContext(traceparent=..., tracestate=...)` validates
  both values and raises `ValueError` on bad input.
- **Java:** `options.withTraceContext(provider)`, where `TraceContextProvider`
  returns a `TraceHeaders` or `null`. `TraceHeaders` rejects a malformed
  `traceparent` and drops an invalid `tracestate`.
- **Clojure:** use the Java SDK.

  ```clojure
  (def options
    (.withTraceContext dev.tagline.Options/DEFAULT
      (reify dev.tagline.TraceContextProvider
        (current [_]
          (when-let [parent (current-traceparent)]
            (dev.tagline.TraceHeaders. parent (current-tracestate)))))))
  ```

  `current-traceparent` and `current-tracestate` stand for whatever your
  tracing library exposes, such as OpenTelemetry's W3C propagator.
