# ADR-0009: Streams: SSE and WebSocket fan-out from functions

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-13  
## Context

Dashboards want live data: charts of sensor metrics, counters and alerts as
they happen. Tenants already compute that data in functions, fed by HTTP,
schedules, document triggers and workers (ADR-0006, ADR-0008), but a
function can only answer one request. Browsers receive pushed data over
Server-Sent Events (SSE) or WebSocket, both of which keep a connection open
for minutes or hours.

Forces:

- A function invocation is bounded by a timeout and CPU limit and runs on a
  small pool (2 workers by default), possibly in a separate process
  (ADR-0007). Holding an invocation open per viewer would let a few
  dashboards starve every other function.
- Data a function computes should only leave once its writes commit, the
  rule the outbox already enforces (ADR-0003).
- Browsers' `EventSource` and `WebSocket` cannot send an `Authorization`
  header, and the API uses admin Basic auth.
- The HTTP transport answered one request per connection and closed it.
- Viewers disconnect and reconnect (laptops sleep, proxies time out), and
  some read slower than data arrives.

## Decision

We will separate producing data from holding connections. Functions publish
to named channels; the platform holds the connections and fans out.

```mermaid
flowchart LR
    W[worker / cron / document trigger / HTTP] --> F[function]
    F -- "publish('stream:metrics', 'point', data)" --> O[(tenant outbox)]
    O -- relay --> H[stream hub<br/>ring buffer per tenant channel]
    H -- SSE --> B1[dashboard]
    H -- WebSocket --> B2[dashboard]
```

- **Publishing.** `publish("stream:<channel>", type, data)` from
  `tagline:events`, with a `stream:<channel>` publish grant. Channels are
  1-64 of `a-z 0-9 - _ .`; types become SSE event names, 1-64 of
  `A-Z a-z 0-9 - _ .`, and may not start with `_` (reserved for the hub).
  Data is JSON or UTF-8 text of at most 64 KiB. These are checked when the
  function publishes, so a bad event fails the call rather than the relay.
  Events go through the tenant outbox, so they leave after commit and in
  order. The relay is woken after every invocation, so an event reaches
  subscribers milliseconds after the function returns instead of at the next
  scan.
- **Hub.** One per server, in memory. Each tenant channel keeps its last 256
  events with sequence numbers; event ids are `<epoch>-<seq>`, the epoch
  naming this hub instance. Relays publish from their threads; the event
  loop writes to subscribers. Channels with no subscribers and no events for
  an hour are dropped. Limits: 64 channels and 256 open streams per tenant.
- **Subscribing.** `GET /stream/:tenant/:channel` answers SSE, or a WebSocket
  when the request asks to upgrade. A new subscriber first gets the buffered
  events (`?replay=N` for the last N, `0` for none), then live ones.
  `Last-Event-ID` (sent by `EventSource` when it reconnects) or
  `?lastEventId=` resumes after that event. If events were lost (beyond the
  ring, or an id from before a restart) the subscriber gets a `_gap` event
  `{"missed": n}` and should reload history from documents.
  - SSE: `id`, `event: <type>` (omitted for type `message`, which arrives on
    `onmessage`), `data`; a `: keepalive` comment every 15 s.
  - WebSocket: one text frame per event, `{"id","type","data"}`, with `data`
    embedded as JSON when it is JSON. The server pings every 15 s, answers
    pings and close frames. Client messages are ignored for now.
- **Slow subscribers.** A subscriber more than 1 MiB behind is disconnected;
  it reconnects with its last id and catches up from the ring. One slow
  dashboard never holds up the others or the relay.
- **Auth.** Subscribing takes admin credentials or a stream token in
  `?token=`. `POST /api/stream-tokens/:tenant` (admin) issues a read-only
  token for listed channels (`*` for all) of one tenant, valid for 1 h by
  default and at most 24 h. Tokens are HMAC-SHA256 signed claims, so they
  need no storage and cannot be revoked before they expire. The key comes
  from `TAGLINE_STREAM_SECRET`, or is random per process, which invalidates
  tokens on restart. Without admin credentials configured, streams are open,
  like the rest of the API.
- **Transport.** `lib/http` gained a stream mode: a handler calls
  `ctx.openStream(handler)`; the server writes the headers without a
  Content-Length, exempts the connection from the idle timeout, and passes
  reads and the close to the owner. SSE formatting and WebSocket framing are
  protocol helpers in `lib/http/stream.zig`; channels, tokens and replay are
  application policy in `src/app/streams`.
- **Tools.** `tagline-fn stream token|list`, `GET /api/streams/:tenant` for
  channel and subscriber counts, and `/streams/dashboard`, a dependency-free
  page that charts every numeric field of a channel's events.

Out of scope:

- Client messages to functions (a `stream` trigger, and connect/disconnect
  events): phase 2.
- History beyond the ring buffer. Persist what a chart needs as documents
  and query it when a dashboard opens.
- Several server instances. The hub is in memory on one node, like the
  relays.
- A live tail of the document change feed. A document trigger that publishes
  to a channel does this today.
- Revoking tokens, per-user scopes, and WebSocket compression.

### Defaults and limits

| Setting | Value |
| --- | --- |
| Ring buffer per channel | 256 events |
| Event size | 64 KiB |
| Channels / open streams per tenant | 64 / 256 |
| Heartbeat | 15 s |
| Slow-subscriber limit | 1 MiB queued |
| Client WebSocket frame | 4 KiB |
| Token lifetime | 1 h default, 24 h max |
| Idle channel dropped after | 1 h |

## Consequences

- Any trigger can feed a live chart: an MQTT worker batch, a cron job
  computing rollups, a document trigger, or an HTTP call. Viewers cost the
  hub memory and a socket, not function capacity.
- Data shown live was committed first, and a reconnecting dashboard resumes
  without gaps or tells the client when it cannot.
- Every stream event is an outbox row, kept 24 h after delivery like other
  rows. At high rates (tens of events per second per tenant) that is a lot
  of rows; if it shows up in disk use, prune delivered `stream:` rows sooner
  or let functions publish to the hub without the outbox.
- Stream events share the tenant relay with function invocations, which it
  delivers one at a time: a slow invocation delays the events queued behind
  it. A separate relay lane for `stream:` destinations is the fix if that
  matters.
- Tokens in query strings can end up in proxy and browser logs. They are
  read-only and short-lived; keep them short.
- Revisit when dashboards need to talk back (phase 2), when one node is not
  enough, or when the outbox volume above becomes a problem.
