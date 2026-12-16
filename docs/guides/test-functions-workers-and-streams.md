# Test functions, workers and streams by hand

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [1. Prepare](#1-prepare)
- [2. Deploy](#2-deploy)
- [3. Watch the streams (SSE)](#3-watch-the-streams-sse)
- [4. HTTP lambdas](#4-http-lambdas)
- [5. Document triggers](#5-document-triggers)
- [6. MQTT worker](#6-mqtt-worker)
- [7. Cron worker](#7-cron-worker)
- [8. WebSocket: browser messages to a function](#8-websocket-browser-messages-to-a-function)
- [9. A workflow of functions](#9-a-workflow-of-functions)
- [10. Debug a failing function](#10-debug-a-failing-function)
- [11. Reset](#11-reset)
- [Troubleshooting](#troubleshooting)

</details>
<!-- docs-nav:end -->

Deploy one example of every trigger to a local server, run each one, and see
that it worked. The examples are in [functions/examples](../../functions/examples):

| Case | File | Trigger | What it does |
|---|---|---|---|
| HTTP lambda | `hello.js` | `--http` | Greets, counts calls in KV |
| HTTP lambda with documents | `orders.js` | `--http` | Validates input, creates `orders/<id>` |
| Public HTTP lambda, whole request | `api.js` | `--request --public` | Routes on method and sub-path, reads query, headers and cookies, sets cookies |
| Document trigger | `order-audit.js` | `--on orders:create,update,delete` | Writes `audit/*`, publishes to the `orders` stream |
| Document trigger, one document | `settings-watch.js` | `--on settings/global:update` | Runs only when `settings/global` is updated |
| Schedule | `heartbeat.js` | `--every 5` | Publishes a point to the `metrics` stream every 5 s |
| MQTT worker | `ingest.js` | worker `--source mqtt://…` | Stores `readings/<sensor>`, streams each reading |
| Cron worker | `report.js` | worker `--cron '* * * * *'` | Summarises readings into `reports/latest` every minute |
| WebSocket messages | `chat.js` | `--on-stream chat:message,connect,disconnect` | Welcomes, acknowledges the sender, broadcasts |
| SSE / WebSocket client | `ws-client.mjs` | — | Prints events, sends what you type |

Each step below says what you should see. Function `log` output appears in the
server's terminal as JSON lines with `"scope":"function"`, and in each
invocation's record: `tagline-fn logs acme` lists them (step 9).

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

## 2. Deploy

In terminal 3, deploy every case:

```sh
functions/examples/deploy.sh
```

Each step prints `{"tenant":"acme","name":…,"version":1,…}`. The script ends
by listing the functions and workers; both workers should show
`"state":"running"`, and `report` has a `nextRunAtMs`.

To test one case at a time, name it. Each section below starts with the
command that deploys only what it needs:

```sh
functions/examples/deploy.sh --list           # the cases and their functions
functions/examples/deploy.sh websocket        # just the chat function
functions/examples/deploy.sh http documents   # several cases
functions/examples/deploy.sh heartbeat        # one function, by name
```

| Case | Deploys |
|---|---|
| `http` | `hello`, `orders` |
| `api` | `api` |
| `documents` | `order-audit`, `settings-watch` |
| `schedule` | `heartbeat` |
| `mqtt` | `ingest` (needs the broker) |
| `cron` | `report` |
| `websocket` | `chat` |

Options: `--tenant <name>` deploys to another tenant (default `acme`), and
`--mqtt <url>` points the MQTT worker at another broker (default
`mqtt://127.0.0.1:1884`). Without the exports from step 1, the script uses the
`make tagline-host-run` defaults (`http://127.0.0.1:9080`, `admin`/`admin`).
It checks the server first and says so if none is running or the login is
wrong. The `tagline-fn` commands in later steps still need the exports. Deploying again creates the next version of each
function, and replaces a worker's spec; that is fine.

## 3. Watch the streams (SSE)

Deploy: `deploy.sh schedule` (the heartbeat feeds the `metrics` channel).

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

Deploy: `deploy.sh http`.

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

### The whole request: headers, cookies, query, any method

Deploy: `deploy.sh api`.

By default a function gets only the JSON body of a `POST`. Deployed with
`--request`, it gets the whole request, at any method and any sub-path of
`/fn/<tenant>/<name>`. With `--public`, anyone may call it without the admin
credentials, so it checks credentials itself. The `api` example has both, and
is written with `tagline:http`, the built-in Express-style router (see
[the reference](../reference/functions-http-router.md)). No `-u admin:admin` is
needed below:

```sh
curl "$TAGLINE_URL/fn/acme/api?name=Ada"
# {"hello":"Ada","from":"127.0.0.1"}
```

See everything the function receives:

```sh
curl -s -H 'Cookie: theme=dark' -H 'X-Tag: one' "$TAGLINE_URL/fn/acme/api/echo?tag=a&tag=b" | jq
```

```json
{
  "method": "GET",
  "path": "/echo",
  "rawPath": "/fn/acme/api/echo",
  "rawQueryString": "tag=a&tag=b",
  "query": { "tag": "a,b" },
  "headers": { "host": "127.0.0.1:9080", "user-agent": "curl/8.21.0", "accept": "*/*", "x-tag": "one" },
  "cookies": { "theme": "dark" },
  "body": null,
  "isBase64Encoded": false,
  "requestContext": { "requestId": "…", "sourceIp": "127.0.0.1", "userAgent": "curl/8.21.0", "timeEpochMs": 1797170754702 }
}
```

A session with cookies. `/login` sets two cookies at once, and `/me` reads
them back. Send JSON with `content-type: application/json`; `curl -d` alone
says the body is a form:

```sh
J='content-type: application/json'
curl -i -c /tmp/jar -X POST "$TAGLINE_URL/fn/acme/api/login" -H "$J" -d '{"user":"ada"}'
# HTTP/1.1 204 No Content
# Set-Cookie: session=…; Max-Age=3600; Path=/fn/; HttpOnly; SameSite=Lax
# Set-Cookie: user=ada; Max-Age=3600; Path=/
curl -b /tmp/jar "$TAGLINE_URL/fn/acme/api/me"     # {"user":"ada"}
curl -i "$TAGLINE_URL/fn/acme/api/me"              # 401 without the cookie
```

Notes, a sub-router mounted at `/notes` behind the session check:

```sh
curl -b /tmp/jar -X POST "$TAGLINE_URL/fn/acme/api/notes" -H "$J" -d '{"text":"buy milk"}'   # 201 {"id":1,...}
curl -b /tmp/jar "$TAGLINE_URL/fn/acme/api/notes"                                          # [{"id":1,"text":"buy milk"}]
curl -b /tmp/jar -X POST "$TAGLINE_URL/fn/acme/api/notes" -H "$J" -d '{}'                  # 422 {"error":"expected {text}"}
curl -b /tmp/jar -X DELETE "$TAGLINE_URL/fn/acme/api/notes/1"                              # 204
curl -i -b /tmp/jar -X PUT "$TAGLINE_URL/fn/acme/api/notes"                                # 405, Allow: GET, POST, HEAD
```

A binary response: the handler sends bytes, which go out base64-encoded with
`isBase64Encoded: true`:

```sh
curl -s -o pixel.gif "$TAGLINE_URL/fn/acme/api/pixel.gif" && file pixel.gif   # GIF image data
```

Functions without `--request` keep the old behaviour. `GET /fn/acme/hello`
answers 405, and a sub-path answers 404. Without `--public`, a call needs the
admin credentials, and the function never sees them: `Authorization` is left
out of `headers`.

### Token authentication: an identity provider's JWTs

`auth` deploys `notes`, a notes API that accepts RS256 tokens from an
identity provider, checks scopes, roles and ownership, and issues
service-to-service tokens. A stand-in provider signs the tokens and serves
its public keys:

```sh
functions/examples/fake-idp.py serve &              # JWKS on http://127.0.0.1:8000
functions/examples/deploy.sh auth                   # secrets, grants and the function
```

`deploy.sh auth` stores the provider's address in tenant secrets and grants
the function `--jwks` for its key set. It prints a generated API key for the
service-token endpoint.

```sh
N=$TAGLINE_URL/fn/acme/notes
ADA=$(functions/examples/fake-idp.py token --sub ada --scope "read:notes write:notes")
BOB=$(functions/examples/fake-idp.py token --sub bob --scope "read:notes write:notes")
RO=$(functions/examples/fake-idp.py token --sub carol --scope read:notes)
ROOT=$(functions/examples/fake-idp.py token --sub root --scope read:notes --role admin)

curl -i "$N/me"                                     # 401, WWW-Authenticate: Bearer
curl -H "authorization: Bearer $ADA" "$N/me"        # {"sub":"ada","scopes":["read:notes","write:notes"],"roles":[]}
curl -H "authorization: Bearer $ADA" -X POST "$N/notes" -H "$J" -d '{"text":"hello"}'   # 201 {"id":"…","text":"hello"}
curl -i -H "authorization: Bearer $RO" -X POST "$N/notes" -H "$J" -d '{"text":"x"}'     # 403 missing scope: write:notes
curl -H "authorization: Bearer $BOB" "$N/notes/<id>"                                    # 403 not your note
curl -H "authorization: Bearer $ROOT" "$N/notes/<id>"                                   # 200: admins see every note
curl -H "authorization: Bearer $BOB" "$N/admin/notes"                                   # 403 requires role: admin
```

Tokens that must fail:

```sh
curl -H "authorization: Bearer $(functions/examples/fake-idp.py token --ttl -120)" "$N/me"            # 401 the token has expired
curl -H "authorization: Bearer $(functions/examples/fake-idp.py token --audience other)" "$N/me"      # 401 not for this audience
curl -H "authorization: Bearer ${ADA%????}AAAA" "$N/me"                                            # 401 signature does not match
```

Key rotation: `functions/examples/fake-idp.py rotate` replaces the
provider's key. A token signed with the new key is refused with `no key …`
until the server refetches the key set. A refetch is allowed once a minute,
so the token is accepted within a minute. Real providers publish a key
before they sign with it, which avoids this window.

Service-to-service tokens: exchange the printed API key for a short-lived
HS256 token, signed with the `service-key` secret:

```sh
ST=$(curl -s -X POST -H "x-api-key: <printed key>" "$N/service/token" -H "$J" -d '{"service":"billing"}' | jq -r .token)
curl -H "authorization: Bearer $ST" "$N/service/count"    # {"caller":"billing","notes":…}
curl -H "authorization: Bearer $ST" "$N/me"               # 401 algorithm HS256 is not accepted
```

`tagline-fn secret list acme` shows the secrets the case stored, by name
only. See [the router's auth middleware](../reference/functions-http-router.md#authentication-and-authorization)
and [tagline:crypto and tagline:secrets](../reference/functions-crypto-and-secrets.md).

## 5. Document triggers

Deploy: `deploy.sh http documents` (the `orders` function creates the first
order; with only `documents`, create it through the data API instead).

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

Deploy: `deploy.sh mqtt` (with the broker from step 1 running).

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

Deploy: `deploy.sh mqtt cron`. The report summarises the readings from the
MQTT step; with no readings it reports `"sensors":0`.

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

Deploy: `deploy.sh websocket`.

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

## 9. A workflow of functions

Deploy: `deploy.sh order-flow`. It deploys four task functions with no
trigger, the workflow `order-flow`
([`order-flow.json`](../../functions/examples/order-flow/order-flow.json)),
and the HTTP entry `order-flow-start`, which starts a run per order. The
language and the APIs are in the [workflows reference](../reference/workflows.md).

```sh
curl -u admin:admin -X POST "$TAGLINE_URL/fn/acme/order-flow-start" \
    -d '{"orderId":"o-1","items":[{"sku":"a","qty":2,"price":5}]}'
# {"runId":"order-o-1"}
tagline-fn workflow run acme order-flow order-o-1
```

The run shows `status: succeeded` and a history of six states: `validate`,
`price`, `route` (the choice), `reserve`, `confirmed` and `store`. The
order is saved in `order_flow_orders`. Other orders take other paths:

| Items | Path | Ends |
| --- | --- | --- |
| a `sku` `"flaky"` | `reserve` fails with `busy`, then runs again 200 ms later | `confirmed` |
| a `sku` `"none"` | `reserve` fails with `out-of-stock`, caught | `review`, with the error at `problem` |
| a total over 1000 | `route` skips `reserve` | `review` |
| none (`[]`) | `validate` throws `invalid-order`, caught | run `failed`: `invalid-order` |

Posting the same `orderId` again starts nothing new. List the runs, or
stop one that is still running:

```sh
tagline-fn workflow runs acme order-flow --status failed
tagline-fn workflow cancel acme order-flow order-o-2
```

Check every path at once:

```sh
functions/examples/order-flow-smoke.sh
```

## 10. Debug a failing function

Make `orders` fail, then find out why with its invocation records, its
trace and a local replay. The commands are described in
[Function logs, invocation records, traces and replay](../reference/functions-observability.md).

Deploy `orders` again with event capture, so its events can be replayed:

```sh
tagline-fn deploy acme orders functions/examples/orders.js --http --documents orders=rw --capture-events
```

Create the same order twice. The second call fails, because `orders/o-1`
already exists:

```sh
tagline-fn invoke acme orders '{"id":"o-1","item":"apple","qty":3}'
tagline-fn invoke acme orders '{"id":"o-1","item":"pear","qty":1}'
# error: 500 Internal Server Error
# {"error":"exception","message":"Error: the document already exists\n    at create (native)\n    …\n    at handler (orders.js:11:82)","invocationId":"6d0e…"}
```

The admin CLI sees the error and the line of the function that failed. A
caller of a public function would see only
`{"error":"exception","message":"the function failed","invocationId":"…"}`.

List the function's invocations, then only the failed ones:

```sh
tagline-fn logs acme orders
tagline-fn logs acme orders --failed
# 2026-12-14T06:39:34.182Z  orders@1  http  exception  1ms  6d0e…  Error: the document already exists
```

Show one invocation with its trace, host calls, stack and log lines. Use the
ID from the list or from the error:

```sh
tagline-fn logs acme --id <invocation-id>
# 6d0e…  orders@1  http  attempt 1
# started 2026-12-14T06:39:34.182Z, queued 0 ms, ran 1 ms: exception
# trace c53e…
# host calls: documents 1 in 0.242 ms
# Error: the document already exists
#     at create (native)
#     at create (<tagline>:3:52)
#     at handler (orders.js:11:82)
```

Run the same event again on this machine. Without data the replay starts
from an empty store, so the create succeeds:

```sh
tagline-fn replay acme <invocation-id>
# [replay] 6d0e…  orders@1  http  attempt 1: exception; running locally against an empty store (pass --data)
# [host] db.create "orders/o-1" 38 bytes -> version 1 (0.450 ms)
# {"statusCode":201,"body":{"id":"o-1","version":1}}
```

With a copy of the tenant's data it fails as it did on the server, and the
trace shows which call failed:

```sh
sqlite3 output/tagline-host/tenants/acme.db ".backup /tmp/acme-copy.db"
tagline-fn replay acme <invocation-id> --data /tmp/acme-copy.db
# [host] db.create "orders/o-1" 38 bytes -> error AlreadyExists (0.257 ms)
# exception: Error: the document already exists
```

Replay writes only to the copy, never to the server. To print host calls
while developing, without a server, use `tagline-fn run <file> --trace`.

A request with a W3C `traceparent` header joins the caller's trace, and the
response carries one back. List the trace's invocations by its ID. A
function that a traced function publishes an event to, and that event's
retries, appear in the same list. The `order-audit` run started by the
document change does not: document triggers start a trace of their own.

```sh
curl -u admin:admin -H 'traceparent: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' \
  -X POST "$TAGLINE_URL/fn/acme/orders" -d '{"item":"pear","qty":2}'
tagline-fn logs acme --trace 0af7651916cd43dd8448eb211c80319c
```

### Step through it on the server

Replay runs on your machine. To step through the failure on the server,
with the tenant's real data, start a debug session for the failed
invocation. The session is described in
[The function debugger](../reference/functions-debugger.md).

```sh
tagline-fn debug acme --invocation <invocation-id> --source functions/examples/orders.js
```

`--source` names your copy of the function's file, so the debugger opens it
when the run pauses and breakpoints you set there apply. It prints a
DevTools URL and a VS Code entry. Both work once; run the
command again for each attempt.

**In Chrome DevTools:**

1. Paste the `devtools://` URL into Chrome's address bar.
2. In *Sources*, check *Pause on caught exceptions* (the debugger pauses on
   every throw either way).
3. Resume. The run stops where `create` throws. The stack shows
   `handler (orders.js)` under the built-in `create`. Select its frame to
   see the event and the variables.
4. Resume again. The run ends and DevTools reports that it disconnected.
   DevTools does not show how the run ended; its record does (below).

**In VS Code:**

1. Add the printed entry to `"configurations"` in `.vscode/launch.json`.
2. Check *Caught Exceptions* under *Breakpoints* in *Run and Debug*, then
   start the entry.
3. The run stops at the throw; the *Call Stack* and *Variables* views show
   the frames as in DevTools.

In this repository you can skip the copying: open `orders.js`, choose
*Tagline: debug current file* and press F5. The failed request is the
latest recorded one, so press Enter in the terminal. See
[From the editor with F5](../reference/functions-debugger.md#from-the-editor-with-f5).

The run sees `orders/o-1`, as the server's invocation did, but whatever it
writes goes to a copy that is discarded. Its record has trigger `debug`:

```sh
tagline-fn logs acme orders --trigger debug
# 2026-12-14T09:11:12.112Z  orders@1  debug  exception  47ms  debug:1e18…  Error: the document already exists
```

Only one session per tenant can be open. If the command answers
`409 session_exists`, finish or close the other one first:

```sh
curl -u admin:admin -X DELETE "$TAGLINE_URL/api/debug/acme/<session>"
```

## 11. Reset

Stop the server with Ctrl-C. Its data is under `output/tagline-host/`; delete
that folder to start from an empty database. Stop mosquitto with Ctrl-C.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `401` from the CLI or `curl` | `TAGLINE_ADMIN_USER`/`TAGLINE_ADMIN_PASS` not exported in that terminal |
| `make tagline-host-run` exits at once with "is the port in use?" or "failed to bind HTTP socket" | Another server holds 9080 or 1883; find it with `ss -ltnp 'sport = :9080'` and stop it |
| `deploy.sh` says "no functions API", or deploy fails with `405 Method Not Allowed` | The server on 9080 is an old build started before functions existed; stop it and run `make tagline-host-run` again |
| `401` on `/stream/...` | Token expired, for another tenant or channel, or issued before a server restart |
| Worker `ingest` stays `connecting` with a `lastError` | The broker is not on 1884, or the `--mqtt` URL given to `deploy.sh` is wrong |
| Nothing in the server log from a triggered function | It may have failed and be waiting for a retry: `tagline-fn logs acme --failed` lists failed invocations with their errors |
| `settings-watch` did not run | Only an update to `settings/global` triggers it; a create or another id does not |
| No `report` yet | Cron runs at the next whole minute; check `nextRunAtMs` in `worker status` |
