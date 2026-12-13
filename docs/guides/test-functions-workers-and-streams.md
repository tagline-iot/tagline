# Test functions, workers and streams by hand

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [1. Prepare](#1-prepare)
- [2. Deploy everything](#2-deploy-everything)
- [3. Watch the streams (SSE)](#3-watch-the-streams-sse)
- [4. HTTP lambdas](#4-http-lambdas)
- [5. Document triggers](#5-document-triggers)
- [6. MQTT worker](#6-mqtt-worker)
- [7. Cron worker](#7-cron-worker)
- [8. WebSocket: browser messages to a function](#8-websocket-browser-messages-to-a-function)
- [9. Reset](#9-reset)
- [Troubleshooting](#troubleshooting)

</details>
<!-- docs-nav:end -->

Deploy one example of every trigger to a local server, run each one, and see
that it worked. The examples are in [functions/examples](../../functions/examples):

| Case | File | Trigger | What it does |
|---|---|---|---|
| HTTP lambda | `hello.js` | `--http` | Greets, counts calls in KV |
| HTTP lambda with documents | `orders.js` | `--http` | Validates input, creates `orders/<id>` |
| Document trigger | `order-audit.js` | `--on orders:create,update,delete` | Writes `audit/*`, publishes to the `orders` stream |
| Document trigger, one document | `settings-watch.js` | `--on settings/global:update` | Runs only when `settings/global` is updated |
| Schedule | `heartbeat.js` | `--every 5` | Publishes a point to the `metrics` stream every 5 s |
| MQTT worker | `ingest.js` | worker `--source mqtt://…` | Stores `readings/<sensor>`, streams each reading |
| Cron worker | `report.js` | worker `--cron '* * * * *'` | Summarises readings into `reports/latest` every minute |
| WebSocket messages | `chat.js` | `--on-stream chat:message,connect,disconnect` | Welcomes, acknowledges the sender, broadcasts |
| SSE / WebSocket client | `ws-client.mjs` | — | Prints events, sends what you type |

Each step below says what you should see. Function `log` output appears in the
server's terminal as JSON lines with `"scope":"function"`.

## 1. Prepare

You need Zig 0.17, `curl`, `jq`, Node 22 or newer (for its built-in
WebSocket), and `mosquitto` with `mosquitto_pub` for the MQTT worker.

Open four terminals in the repository root.

**Terminal 1: the server** (HTTP on port 9080, admin `admin`/`admin`):

```sh
make tagline-host-run
```

You should see `http listener started` with `"port":9080`.

**Terminal 2: an MQTT broker** for the worker to read from. The server
itself listens for MQTT on 1883, so run the broker on 1884:

```sh
mosquitto -p 1884 -v
```

**Terminal 3: the CLI.** Build it and set the connection variables, which every
later command uses:

```sh
(cd functions && zig build)
export PATH="$PWD/functions/zig-out/bin:$PATH"
export TAGLINE_URL=http://127.0.0.1:9080 TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin
```

Terminal 4 is for watching streams.

## 2. Deploy everything

In terminal 3:

```sh
functions/examples/deploy.sh acme
```

Each step prints `{"tenant":"acme","name":…,"version":1,…}`. The script ends
by listing the functions and workers; both workers should show
`"state":"running"`, and `report` has a `nextRunAtMs`. If you have no broker,
run `functions/examples/deploy.sh acme none` to skip the MQTT worker.

Running the script again deploys version 2 of each function; that is fine.

## 3. Watch the streams (SSE)

Do this before the next steps so you see events arrive live. In terminal 4:

```sh
TOKEN=$(tagline-fn stream token acme metrics orders | jq -r .token)
curl -N "$TAGLINE_URL/stream/acme/metrics?token=$TOKEN"
```

Within 5 s, the heartbeat appears, and keeps coming:

```text
id: 1a26f958654-1
event: point
data: {"beats":1,"lagMs":976}
```

You don't need admin credentials here; the token is enough. Tokens last an
hour by default (`--ttl` changes this) and stop working when the server
restarts, unless `TAGLINE_STREAM_SECRET` is set.

A new subscriber first receives the channel's recent events (up to 256), then
live ones. Add `&replay=0` to the URL to get only new events.

### The dashboard

Open the chart in a browser (use the same `$TOKEN`; `echo $TOKEN` prints it):

```text
http://127.0.0.1:9080/streams/dashboard?tenant=acme&channel=metrics&token=<TOKEN>
```

It plots every numeric field of each event: `beats` and `lagMs` from the
heartbeat, and `s1`, `s2` once the MQTT step runs.

## 4. HTTP lambdas

```sh
tagline-fn invoke acme hello '{"name":"Ada"}'
```

You get `{"message":"Hello Ada","count":1,"invocationId":"…"}`, and `count`
goes up on every call. The same call with `curl`:

```sh
curl -u admin:admin -X POST "$TAGLINE_URL/fn/acme/hello" -d '{"name":"curl"}'
```

Asynchronous: the call returns at once with an `invocationId`, and the
greeting appears in the server log a moment later:

```sh
tagline-fn invoke acme hello '{"name":"later"}' --async
```

The function decides the response status. A bad request returns 400:

```sh
curl -u admin:admin -w ' %{http_code}\n' -X POST "$TAGLINE_URL/fn/acme/orders" -d '{"item":1}'
# {"error":"expected {item: string, qty: number}"} 400
```

## 5. Document triggers

Create an order through the `orders` function, then change it through the
data API:

```sh
tagline-fn invoke acme orders '{"id":"o-1","item":"widget","qty":3}'
curl -u admin:admin -X PATCH "$TAGLINE_URL/api/data/acme/orders/o-1" -d '{"status":"shipped"}'
```

Each change runs `order-audit`. Check the audit entries:

```sh
curl -s -u admin:admin -X POST "$TAGLINE_URL/api/query/acme/audit" -d '{}' | jq '.docs[].data'
```

You should see two entries, `"op":"create"` with `"status":"new"`, then
`"op":"update"` with `"status":"shipped"`. To see the same changes live, watch
the `orders` channel in terminal 4:

```sh
curl -N "$TAGLINE_URL/stream/acme/orders?token=$TOKEN"
# event: order
# data: {"id":"o-1","op":"create","qty":3}
```

Now the filtered trigger. Only an **update** to **`settings/global`** runs
`settings-watch`:

```sh
curl -u admin:admin -X PUT   "$TAGLINE_URL/api/data/acme/settings/other"  -d '{"x":1}'          # other id: nothing
curl -u admin:admin -X PUT   "$TAGLINE_URL/api/data/acme/settings/global" -d '{"theme":"dark"}' # create: nothing
curl -u admin:admin -X PATCH "$TAGLINE_URL/api/data/acme/settings/global" -d '{"theme":"light"}' # runs
```

The server log shows exactly one line from it:
`settings/global is now version 2 (change #1)`.

The raw change feed shows every write in order:

```sh
curl -s -u admin:admin "$TAGLINE_URL/api/changes/acme?after=0&limit=20" | jq -c '.changes[] | [.seq, .collection, .id, .op]'
```

## 6. MQTT worker

Publish a few readings to the broker:

```sh
for t in 21 22 23; do
  mosquitto_pub -p 1884 -q 1 -t sensors/s1/telemetry -m "{\"temp\":$t}"
  mosquitto_pub -p 1884 -q 1 -t sensors/s2/telemetry -m "{\"temp\":1${t#2}}"
done
mosquitto_pub -p 1884 -t sensors/s3/telemetry -m 'not json'
```

What you should see:

- In the `metrics` stream and the dashboard: points such as `{"s1":21}` and `{"s2":11}`.
- In the server log: `skipping non-JSON payload on sensors/s3/telemetry`.
- The latest reading per sensor, with `s1` at 23 and `s2` at 13:

```sh
curl -s -u admin:admin -X POST "$TAGLINE_URL/api/query/acme/readings" -d '{}' | jq -c '.docs[] | [.id, .data.temp]'
```

Worker status shows the counters going up:

```sh
tagline-fn worker status acme ingest | jq .status
```

Pause and resume. Messages published while the worker is paused are kept by
the broker, because the worker's session is persistent, and delivered after
it resumes:

```sh
tagline-fn worker pause acme ingest
mosquitto_pub -p 1884 -q 1 -t sensors/s1/telemetry -m '{"temp":30}'
tagline-fn worker resume acme ingest
```

## 7. Cron worker

`report` runs at the start of every minute (UTC). Wait for the next minute,
then:

```sh
curl -s -u admin:admin "$TAGLINE_URL/api/data/acme/reports/latest" | jq .data
# {"sensors":2,"min":13,"max":23,"scheduledAtMs":…}
tagline-fn worker status acme report | jq '.status | {state, batches, nextRunAtMs}'
```

The server log shows `report: 2 sensors, min 13, max 23`. Cron also accepts
`*/15 * * * *`, `0 3 * * mon-fri`, `@hourly` and `@daily`.

## 8. WebSocket: browser messages to a function

Issue one token that may send and one that may only read:

```sh
SEND=$(tagline-fn stream token acme chat --send | jq -r .token)
READ=$(tagline-fn stream token acme chat | jq -r .token)
```

In terminal 4, connect a read-only viewer:

```sh
node functions/examples/ws-client.mjs "ws://127.0.0.1:9080/stream/acme/chat?token=$READ&replay=0"
```

It receives `welcome` with its own `connectionId` (sent only to it), then
`joined`. The `READ` variable lives in terminal 3, so copy the token across or
export it there too.

In terminal 3, connect a sender and type a few lines:

```sh
node functions/examples/ws-client.mjs "ws://127.0.0.1:9080/stream/acme/chat?token=$SEND&replay=0"
{"text":"hello"}
plain text works too
```

What each side sees:

| Event | Sender | Viewer |
|---|---|---|
| `welcome` (to one connection, `"id":null`) | its own | its own |
| `joined` | yes | yes |
| `ack` for each line (to one connection) | yes | no |
| `said` for each line (broadcast) | yes | yes |
| `left` when the sender presses Ctrl-D | — | yes |

JSON lines arrive in the function as objects and anything else as a string.
Try typing in the viewer: it gets
`{"type":"_error","data":{"code":"send-denied",…}}`.

The dashboard can send too. Open it with `channel=chat`, the `SEND` token and
the WebSocket transport, and a send box appears once it connects.

Other refusals arrive as `_error` with a code:

- `rate-limited`: more than 10 messages per second, with a burst of 20;
- `unsupported`: binary frames;
- `no-listener`: no function has a stream trigger for the channel.

A message over 16 KiB closes the connection with code 1009.

## 9. Reset

Stop the server with Ctrl-C. Its data is under `output/tagline-host/`; delete
that folder to start from an empty database. Stop mosquitto with Ctrl-C.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `401` from the CLI or `curl` | `TAGLINE_ADMIN_USER`/`TAGLINE_ADMIN_PASS` not exported in that terminal |
| `401` on `/stream/...` | Token expired, for another tenant or channel, or issued before a server restart |
| Worker `ingest` stays `connecting` with a `lastError` | The broker is not on 1884, or the URL given to `deploy.sh` is wrong |
| Nothing in the server log from a triggered function | It may have failed and be waiting for a retry; look for `warn` or `error` lines in the server log |
| `settings-watch` did not run | Only an update to `settings/global` triggers it; a create or another id does not |
| No `report` yet | Cron runs at the next whole minute; check `nextRunAtMs` in `worker status` |
