# Building an application on functions

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [The parts](#the-parts)
- [One router, one deployment](#one-router-one-deployment)
- [Accounts, sessions and CSRF](#accounts-sessions-and-csrf)
- [Orders: one transaction each](#orders-one-transaction-each)
- [State that depends on time](#state-that-depends-on-time)
- [Workflows](#workflows)
- [Steps that may run twice](#steps-that-may-run-twice)
- [Live pages](#live-pages)
- [Chat](#chat)
- [Who is online](#who-is-online)
- [Scheduled jobs](#scheduled-jobs)
- [Document triggers](#document-triggers)
- [Limits to design for](#limits-to-design-for)
- [Measured](#measured)
- [Testing](#testing)
- [LNS administration and IoT per tenant](#lns-administration-and-iot-per-tenant)

</details>
<!-- docs-nav:end -->

How the features of functions fit together in a whole application, with code
from one that runs: [Star Settlers](../../game/README.md), a multiplayer
browser game in `game/`. It uses HTTP functions that render HTML, documents
and transactions, workflows, scheduled jobs, document triggers and live
streams, and nothing outside tagline.

The [last section](#lns-administration-and-iot-per-tenant) applies the same
patterns to LNS administration and to IoT applications of a tenant. The
reference pages linked from each section hold the complete API.

## The parts

| Feature | In the game | Code |
| --- | --- | --- |
| HTTP function, HTML, htmx | Every page, form and fragment | [src/app.js](../../game/src/app.js), [src/views/](../../game/src/views/layout.js) |
| Passwords, sessions, CSRF | Player accounts | [src/web/auth.js](../../game/src/web/auth.js) |
| Documents and transactions | Planets, fleets, battles, reports | [src/world/](../../game/src/world/planets.js) |
| Workflow: wait, task, choice | Building, shipyard and research queues | [workflows/queue.json](../../game/workflows/queue.json) |
| Workflow: retry, loop, parallel, catch | Flights and battles in rounds | [workflows/mission.json](../../game/workflows/mission.json) |
| Schedule (`--every`) | Repair and cleaning up | [src/tasks/world-tick.js](../../game/src/tasks/world-tick.js) |
| Cron worker | Leaderboard, every minute | [src/tasks/leaderboard.js](../../game/src/tasks/leaderboard.js) |
| Document trigger | A message for each new report | [src/tasks/notify.js](../../game/src/tasks/notify.js) |
| Stream trigger, `streamSubscribers` | Who is online | [src/world/presence.js](../../game/src/world/presence.js), [src/tasks/presence.js](../../game/src/tasks/presence.js) |
| Streams (SSE) | Attack alarms, finished work, battle rounds | [src/world/live.js](../../game/src/world/live.js), [src/views/parts.js](../../game/src/views/parts.js) |
| Tenant assets | Style sheet, sprites, fonts, scripts | [assets/](../../game/assets/game.js) |

The code has layers, and each imports only the ones above it:

```text
rules/   pure functions: prices, times, production, combat. No tagline: imports,
         so plain unit tests cover them
world/   what may happen, and the documents it changes. Takes a transaction `tx`
views/   HTML from data
tasks/   the handlers of workflow steps, jobs and triggers: a few lines each
app.js   the router
```

Keep handlers thin. The same rule then holds whether an order comes from a
page, a workflow step or a repair job.

## One router, one deployment

One function answers all pages of the application. It is deployed with every
file it imports, and with a grant for each thing it touches
([game/deploy.sh](../../game/deploy.sh)):

```sh
tagline-fn deploy game game src/app.js --request --public \
    --documents game_players=rw --documents game_planets=rw … \
    --workflow game-queue --workflow game-return --workflow game-mission \
    --publish 'stream:player-*' --publish stream:world \
    --secret game-session-key --secret game-csrf \
    --memory-mb 32 --concurrency 16
```

- `--request` gives the handler the whole HTTP request. `--public` lets
  requests in without the admin login, so **the function itself must check
  who is asking**.
- `--publish 'stream:player-*'` grants every channel with that prefix. Use it
  for channels named after a user, a device or a site. `stream:*` is refused.
- Functions that only a workflow runs are deployed with `--no-trigger`, so
  they have no URL.

A page answers a browser with the whole document and htmx with the part that
changes:

```js
function send(req, res, view, body, messages) {
    view.hud = planetViews.Hud(req, view);
    const main = Main(req, view, body, messages);
    return render(req, res, { fragment: main, page: () => Shell(req, view, main) });
}
```

`html` escapes every value, so views need no escaping of their own. See
[tagline:http](functions-http-router.md), [tagline:html](functions-html.md)
and [tagline:htmx](functions-htmx.md).

## Accounts, sessions and CSRF

Three middlewares protect a public function. Their order matters: routes
declared before `signedIn` are open to visitors.

```js
app.use(htmx(), csrf({ secret: () => secrets.require("game-csrf") }), session);
app.get("/login", …);
app.post("/login", …);
app.use(signedIn);
app.get("/p/:planet/:page", …);   // from here on, req.playerId is set
```

The session is a signed token in a cookie that scripts cannot read:

```js
const token = await jwt.sign({ sub: id }, await key(), {
    audience: AUDIENCE,
    expiresIn: SESSION_SECONDS,
});
res.cookie(COOKIE, token, { path: req.prefix || "/", httpOnly: true, sameSite: "lax", secure, maxAge });
```

- Passwords are stored as Argon2id hashes (`hashPassword`), in a collection
  apart from the user, so that no page can load them by accident.
- Signing in with an unknown name verifies a dummy hash. It then takes as
  long as a wrong password, and does not tell which names exist.
- A token cannot be withdrawn before it expires. Where that is needed, keep a
  session document and look it up.
- The secrets are made once by `deploy.sh` and never leave the server's
  secret store. See [crypto and secrets](functions-crypto-and-secrets.md).
- **Check ownership where data is loaded**, not in each route. `loadView`
  answers 404 for a planet of someone else, and every page goes through it.

## Orders: one transaction each

Every change is one transaction: read, decide, write, start a workflow,
publish. All of it happens, or none.

```js
function order(path, page, give) {
    app.post(`/p/:planet/${path}`, async (req, res) => {
        try {
            const notice = transaction((tx) => {
                const now = Date.now();
                const player = playerNow(tx, req.playerId, now);
                return give(tx, { planetId: req.params.planet, player, universe: universeOf(tx), now }, req);
            });
            return await showPage(req, res, page, { notice });
        } catch (error) {
            if (!(error instanceof Refusal)) throw error;
            res.status(422);
            return showPage(req, res, page, { error: error.message });
        }
    });
}
```

- A `Refusal` is a rule that said no. It rolls the transaction back and
  becomes a message on the page. Any other error is a defect: it is logged
  and answered with 500.
- Two orders at the same moment cannot both spend the same resources: one
  transaction sees the result of the other.
- The callback is synchronous. Hash passwords and call other services before
  it.
- `start()` and `publish()` inside the callback take effect only if it
  commits. No workflow can run for an order that was rolled back.

Let a thing be in exactly one document. A fleet leaves its planet in the
transaction that creates the mission, and returns in the one that deletes it.
No crash can then lose or double it.

### Goods that are promised

An offer on the game's market takes the goods out of the seller's stores in the
transaction that posts it ([world/market.js](../../game/src/world/market.js)).
Nothing can be sold twice, and taking the offer needs no check of the seller.
Whoever deletes the offer document has it: of two buyers at the same moment,
one finds it gone and gets a `Refusal`. The delivery is a workflow run of its
own for each side.

### When a thing changes its owner

A conquered planet goes to another player in one transaction
([world/conquest.js](../../game/src/world/conquest.js)). The same questions
come up when a device moves to another tenant or user:

- **Copies of the owner.** The planet, both players' lists and the fleets on
  their way name the owner. `tx.db.query` finds those fleets inside the
  transaction; it needs an index on the field, `game_missions/to`.
- **Work in progress.** The new owner's document names no workflow runs, so
  the old ones end at their next step.
- **What comes later.** Whatever refers to the thing checks the owner when it
  arrives. A fleet whose planet was lost lands on its owner's homeworld.
- **Open pages.** The former owner may still have pages of the planet open.
  Their next request leads to the reports of the homeworld (`onOwnPlanet` in
  [app.js](../../game/src/app.js)). The event that makes them ask goes out in
  the transaction that writes the report, so the report is there.

### Start over

A new round of the game clears the world and keeps the accounts
([tasks/round.js](../../game/src/tasks/round.js)). Clearing the test data of a
tenant is the same work, and more than one transaction can hold:

- **Close the door first.** One transaction marks the round as "preparing".
  Every order reads the mark in its own transaction and is refused.
- **Delete in batches.** Each call deletes up to 500 documents, 100 to a
  transaction, and answers whether it is done; the deployment calls until it is.
  A call that is lost costs nothing: the next one goes on, because the mark is
  still there.
- **Workflow runs need no cancelling.** Their next step finds its document gone
  and ends. Every task therefore has an answer for a missing document.
- **Ask twice.** While nobody has won, the function refuses without
  `--abandon`.

## State that depends on time

The game never updates a store every second. A document holds a state and
the time it was true, and a pure function works out the present:

```js
export function planetNow(tx, id, universe, now) {
    const stored = read(tx, PLANETS, id);
    if (!stored) return null;
    const { research = {} } = playerNow(tx, stored.ownerId, now) ?? {};
    return advance(stored, research, universe, now);   // rules/planet.js, pure
}
```

- Pages call it and show the result without saving, so reading costs no
  write.
- Orders, workflow steps and repairs call it and save.
- It does not matter how often or how late it is called.
  [test/planet.test.js](../../game/test/planet.test.js) checks that.

A value that recovers needs no job either. A planet's loyalty is stored as
`{ value, at }`, and [rules/loyalty.js](../../game/src/rules/loyalty.js) adds
what has come back since.

This turns a workflow step from "add one level" into "bring this up to date".
Such a step is harmless when it runs late or twice.

In the browser, a small script counts numbers on from `data-` attributes the
server wrote. The server is asked again only when something happened.

### A picture that moves

The map of the galaxy page is drawn with PixiJS
([assets/map.js](../../game/assets/map.js)) and shows ships in flight without
asking the server again. The same works for vehicles, or for gateways and
their devices on a floor plan:

- **Live parts can carry data.** The page holds two parts with JSON instead of
  HTML ([views/chart.js](../../game/src/views/chart.js)). htmx replaces them
  like any other, and the script draws again on `htmx:afterSwap`. Write JSON
  into a `<script type="application/json">`, with every `<` as `\u003c`.
- **The server sends when, not where.** A flight carries both ends of its way,
  its time of arrival and how long it takes. The script puts the ship there
  in every frame. An event is needed only when the plan changes.
- **One part per audience.** Planets follow the `world` channel, fleets the
  player's own. A fleet that starts does not load a thousand planets again.
- **What the user chose stays in the script.** Zoom and position live there,
  and survive every swap.
- **Share the rules.** The script imports
  [rules/chart.js](../../game/src/rules/chart.js), the same file as the
  server; `deploy.sh` uploads it with the assets.
- **Load large libraries when needed.** PixiJS has 900 KB. It comes with a
  dynamic `import()` when the map is opened first.

### Act without leaving the page

A mission opens the fleet form in a `<dialog>` that lies outside `#main`
(`Launch` in [views/space.js](../../game/src/views/space.js)). The answer to
an order that went through holds only a message, swapped out of band. That
leaves the window empty, and the script closes it. A refusal is answered with
422 and `HX-Retarget` to a line in the window, so what was typed stays. The
link's `href` still leads to the fleet page, for a new tab.

### New versions of scripts and styles

Assets are cached for five minutes, and htmx changes pages without loading
styles and scripts again. After a deployment a page can show new HTML with old
styles. [web/assets.js](../../game/src/web/assets.js) prevents both:

- `deploy.sh` writes a hash of all assets to a settings document, and every
  address ends in `?v=<hash>`.
- The page sends the hash it was made with in a header (`hx-headers`). If it
  is not the present one, the next page is loaded as a whole.

### Show many documents at once

A page over all planets must not read all planets: with 1,000 of them that
took more than the 100 ms of CPU a function has by default. Two things
helped, and the page now takes about 15 ms:

- **A summary written with the original.** [world/map.js](../../game/src/world/map.js)
  keeps what the map shows, in blocks of 50 systems, because a document holds
  at most 256 KiB. It is written in the transaction that founds, renames or
  conquers a planet. Deploying rebuilds it, which also fills it the first time.
- **Data instead of markup.** `html` checks the place of every value it is
  given, too much for a thousand equal rows. Send them as JSON, or build
  strings, `escape` what users wrote, and pass them to `raw`.

## Workflows

A queue is a loop: wait until its next deadline, do what is due, and go on
until nothing is left.

```json
{
  "start": "wait",
  "states": {
    "wait": {"type": "wait", "untilPath": "$.until", "next": "advance"},
    "advance": {
      "type": "task", "function": "game-queue-advance", "resultPath": "$.until", "next": "more",
      "retry": [{"errors": ["*"], "maxAttempts": 5, "backoffMs": 500, "backoffRate": 2}]
    },
    "more": {"type": "choice", "choices": [{"path": "$.until", "isNull": true, "next": "done"}], "default": "wait"},
    "done": {"type": "succeed"}
  }
}
```

The task returns the next deadline, or `null`. The document stays the only
truth; the run carries just an id and a time.

`game-mission` shows the rest:

- **Waiting for a turn.** The task throws an error with `code: "busy"`, and
  the first of two retry rules tries again every 2 s, up to 100 times. All
  other errors meet the second rule, with 5 attempts.
- **A loop with pauses.** Battle rounds: `aim` (choice) → `pause` (wait) →
  `round` (task) → `aim`. Each round is a task of its own with its own CPU
  limit, and players see it as it is fought.
- **Parallel work.** Both sides' reports are branches of a `parallel` state.
  Its `catch` sends the fleet home even if a report cannot be written.

Give every task a `retry`. Without one, the first error fails the run for
good. See [Workflows](workflows.md).

## Steps that may run twice

A server that is killed after a step's commit but before its acknowledgement
runs the step again. Four habits make this safe:

1. **Name the run in the document.** Choose the run id yourself and store it
   in the same transaction. A step of a run that is no longer named does
   nothing. This is also how something is cancelled or replaced: name another
   run, and leave the old one to end by itself.

   ```js
   function follow(planet, id, queue, until) {
       const run = randomUUID();
       start("game-queue", { queue, id, until }, { runId: run });
       return { ...planet, runs: { ...planet.runs, [queue]: run } };
   }
   ```

   ```js
   if (!current || current.planet.runs?.[queue] !== run) return null;
   ```

2. **Check the state you expect.** `land` acts only on a mission that is
   `returning`; `fightNext` gets the number of the last round and does
   nothing if a later one was fought.
3. **Build ids from what they are about.** A report's id is
   `<mission>-arrived`, so writing it twice leaves one report.
4. **Take chance from a seed.** The dice of a round come from
   `"<mission>:<round>"`, so repeating it gives the same result.

Return the current state when there was nothing to do, so that the run goes
on correctly after the repeated step.

## Live pages

An event reaches the browser over one Server-Sent Events stream per open
page. The page gets a token that can read only the player's own channel:

```js
const channel = playerChannel(view.player.id);   // "player-<id>"
const token = streamToken(channel, { ttlSeconds: 12 * 3600 });
html`<div id="app" ${hx({
    ext: "sse",
    sseConnect: `/stream/${req.context.tenant}/${channel}?replay=0&token=${token}`,
})}>…</div>`;
```

Send one of two kinds of event:

- **A signal**, without data: "a planet changed". The parts of the page that
  show planets load themselves again. A page can then show neither more than
  the user may see nor an older state than the database has, and needs no
  code to merge changes.
- **HTML**, for messages that stand alone, such as "Attack!".

```js
export const Live = (path, events, body, { spreadMs = 0 } = {}) => {
    const delay = 150 + Math.floor(Math.random() * spreadMs);
    return html`<div class="live" ${hx({
        get: path,
        trigger: [...events.map((name) => `sse:${name}`), "sse:_gap", "late"]
            .map((event) => `${event} delay:${delay}ms`)
            .join(", "),
        swap: "outerHTML",
    })}>${body}</div>`;
};
```

- The `delay` makes one request out of a burst of events.
- `_gap` comes after a reconnect that missed events. Always listen for it.
- `spreadMs` is for channels that many pages share. Without it, one event
  makes all of them ask in the same moment.
- `late` is sent by the page's script when a countdown ended and nothing
  followed, or after a 503. An event can be sent in the moment before a page
  is connected, so a live page needs such a fallback.
- An element inside another inherits its `hx-target` and `hx-swap`, also for
  events it swaps in. Set both on every element that loads something of its
  own. The fleet page once vanished because its fuel estimate inherited
  `#main`; only a [test in a real browser](#testing) shows such a mistake.
- A browser opens about six connections to a server over HTTP/1.1, and each
  stream holds one. The game's pages have one stream, and a second one, for
  the `world` channel, only where they show something of it.
- Set `TAGLINE_STREAM_SECRET`. Without it, a restart makes all tokens
  invalid, and open pages have to be loaded again.

Publish with `tx.publish(…)` in the transaction that made the change. The
event then leaves only after the commit, and in order.

## Chat

[src/world/chat.js](../../game/src/world/chat.js) has a room for everyone and
conversations of two. They use the two kinds of events on purpose:

| | Everyone | A conversation |
| --- | --- | --- |
| Channel | `world`, which every chat page follows | `player-<id>` of the two |
| Event | The message as HTML, added to the log | A signal; the log loads itself again |
| Why | A hundred pages need not ask for one line | Private text goes to no shared channel, and loading it marks it as read |

```js
if (recipient) {
    tell(tx, to, "dm");
    tell(tx, player.id, "dm");
    tell(tx, to, "toast", notify(message, recipient));   // on whatever page they are
} else {
    tellWorld(tx, "chat", show({ id, ...message }));
}
```

- **The room's name comes from the session**, not from the request:
  `roomOf(player.id, peer)` sorts the two ids. Nobody can ask for a
  conversation they are not in.
- **No message is missed or shown twice.** The page connects with
  `?replay=50`, which sends the latest events again, among them those
  published between making the page and connecting. Each message has an `id`,
  and the page's script drops one it has already (`htmx:sseBeforeMessage`).
- **A limit per player** is part of the transaction: at most 5 messages in 10
  seconds, counted in the player's own document.
- `html` escapes the text, in the page and in the event.

## Who is online

A commander is online while a page of theirs has its stream open. The server
knows that, so nothing is stored that could be wrong after a crash:

```js
import { streamSubscribers } from "tagline:events";

streamSubscribers("player-*");   // { "player-ann": 2, "player-ben": 1 }: open streams
```

Changes come from a stream trigger for all channels with the prefix:

```sh
tagline-fn deploy game game-presence src/tasks/presence.js \
    --on-stream 'player-*:connect,disconnect' --workflow game-absence …
```

```js
export function pageChanged(tx, { id, kind, now, mark }) {
    if (kind === "disconnect") {
        // Loading another page also disconnects. Look again in a moment.
        if (!isOnline(id)) start("game-absence", { id });
        return;
    }
    if (!isOnline(id)) return;
    tx.db.set(PRESENCE, id, { name: player.name, seenAt: now });
    tellWorld(tx, `status-${id}`, mark(true));
}
```

- **Ask, do not count.** Connect and disconnect events are a reason to look,
  not something to add up. They can come twice, and a server that is killed
  sends no disconnects.
- **A pause before "offline".** The workflow `game-absence` waits 4 s and
  looks again. Without it, everyone would blink with each page they load.
- **An event per player.** The mark beside a name listens to
  `status-<id>` alone and gets its new content with the event. A page with
  50 marks makes no request when one changes.
- Documents hold only what the hub cannot know: when somebody was last here.

For devices, the same call tells whether anyone is watching a live view, so
that a function can publish values more often only while someone looks.

## Scheduled jobs

| | Schedule trigger | Cron worker |
| --- | --- | --- |
| Deployed with | `tagline-fn deploy … --every 30` | `tagline-fn worker deploy … --cron '* * * * *'` |
| In the game | Repair, cleaning up | Leaderboard |
| Choose it for | An interval in seconds | A time of day or week (UTC); a job to pause or roll back by itself |

- **Repair.** Every document that waits for something has an indexed `dueAt`.
  The job looks for ones long overdue and starts a new run. This finds work
  only if a run failed for good, for instance because of a defect in a task
  that has been fixed since.
- **One transaction per item**, so that one bad document does not hold back
  the others, and pages never wait for the whole job.
- **Bounded work.** Each run handles a limited number of items. The next one
  goes on.
- **Prepared answers.** The leaderboard reads everything once a minute and
  writes one document. The page reads that one, however many players there are.
- `--concurrency 1` keeps a slow job from overlapping with itself.

One schedule can also play many parts that each have their own pace. The
computer players of the game are documents with a `nextAt`;
[tasks/bots.js](../../game/src/tasks/bots.js) runs every 5 seconds and lets
those that are due take a turn. Three things keep it safe:

- The turn writes the next `nextAt` before it does anything else, so one that
  fails is not repeated at once and does not hold back the others.
- A run takes only a few turns, which keeps it inside the CPU and event limits.
- What a bot *wants* is a pure function in
  [rules/bot.js](../../game/src/rules/bot.js), and what it *does* goes through
  the same order functions as a request from a person. A wrong idea is a
  `Refusal`, not a broken world.

Simulated devices for testing a tenant can be built the same way.

Do not use a schedule for single deadlines. A workflow is exact and costs
nothing while it waits.

## Document triggers

```sh
tagline-fn deploy game game-notify src/tasks/notify.js --on game_reports:create --publish 'stream:player-*'
```

```js
export function handler({ data }) {
    transaction((tx) => {
        tell(tx, data.playerId, "toast", String(ReportToast(data)));
        tell(tx, data.playerId, "reports");
    });
}
```

Whatever writes a report need not know how players hear of it. Two things to
know:

- A trigger runs up to a second after the write. Publish in the transaction
  itself when that is too late.
- A function triggered by a collection that it also writes triggers itself,
  and nothing stops the loop. Restrict it to `create`, or write elsewhere.

## Limits to design for

| Limit | Value | Setting | What the application does |
| --- | --- | --- | --- |
| Worker threads or processes | 2 | `TAGLINE_FUNCTION_WORKERS` | CPU-heavy work is split into steps |
| HTTP invocations of a tenant, running or waiting | 16 | `TAGLINE_FUNCTION_TENANT_LIMIT` | More get 503 with `Retry-After`; live parts try again, a refused order says so |
| Stream channels of a tenant | 256 | `TAGLINE_STREAM_CHANNELS` | At the limit, the quietest channel nobody watches gives way to a new one |
| Open streams of a tenant | 256 | `TAGLINE_STREAM_SUBSCRIBERS` | Raise it to the number of open pages expected |
| Background deliveries of a tenant at a time | 4 | | See below |
| Documents from one query; from one `getMany` | 1,000; 100 | | Pages through with `cursor`, 100 at a time |
| Events published by one invocation | 64 | | Repairs five items at a time |
| Data of an event | 64 KiB | | Signals instead of data |
| A document written by a function | 256 KiB | | Reports of a battle are documents of their own |

Asynchronous work of a tenant is delivered in **lanes**. All streams share one
lane, each workflow run has its own, and so has each function that is invoked
in the background. Order is kept inside a lane, and up to four lanes are
served at once. A slow job therefore delays neither events nor workflows,
but events published by two functions at the same time have no order between
them. ([ADR-0009](../adr/0009-streams-sse-and-websocket-fan-out-from-functions.md))

A worker compiles a function's modules once and keeps the bytecode. Global
state is still new in every invocation: never keep anything in a module
variable.

## Measured

`make tagline-game-bench` on an AMD Ryzen 5 PRO 5650U, with two workers, 100
players with an open stream each, and 16 clients. Server and clients share the
machine.

| | Before the fixes | Now |
| --- | --- | --- |
| Streams open, of 100 | 64 | 100 |
| Page parts | 147 requests/s, p50 108 ms | 260–310 requests/s, p50 52 ms |
| The same with one order in five requests | | 290 requests/s, p50 54 ms, p99 66 ms |
| From an order to its event in the browser | p50 121 ms (40 players) | p50 55 ms, p99 67 ms |
| From a building's deadline to its event | p50 574 ms | p50 6 ms, p99 60 ms |
| The same after a `kill -9` during construction | | p50 0.9 s, max 1.4 s |
| Failed invocations | | none |

The p50 of page parts is mostly waiting: 16 clients share two workers. One
invocation takes 4 to 10 ms.

Writing the game brought these problems to light. They are fixed in the
platform, with tests:

| Found | Now |
| --- | --- |
| A slow invocation held back all events and workflows of its tenant | Lanes in the relay (`src/app/outbox/relay.zig`) |
| A workflow's wait ended up to a second late | The relay wakes when the next event is due |
| After a crash, work in progress stood still until its lease ran out | Leases of a tenant are given back when its store opens |
| A busy pool used up delivery attempts, and work ended as a dead letter | A busy pool puts the event off; it is not an attempt |
| 10,000 waiting events stopped a relay for good | Only events being delivered count |
| The 65th stream channel of a tenant was refused | 256, configurable, and unused ones give way |
| A channel per user needed a grant per user | Grants for a prefix |
| Functions could not see who is connected, and a stream trigger took one channel or all | `streamSubscribers()`, and triggers for a prefix |
| A function without a trigger flag got an HTTP trigger | `--no-trigger` |
| Every invocation compiled all modules again | Bytecode is kept (`functions/src/module_cache.zig`) |

## Testing

- **Rules** are pure, so [unit tests](../../game/test/rules.test.js) import
  them directly: `make tagline-game-test`.
- **The whole** runs on a real server. [e2e/server.js](../../game/e2e/server.js)
  starts one on a free port and in a new directory and deploys to it;
  [e2e/commander.js](../../game/e2e/commander.js) is a browser without a
  screen: cookies, CSRF token, htmx requests and the stream.
  `make tagline-game-e2e` runs ten files side by side.
- **Some pages in a real browser.** [e2e/browser.test.js](../../game/e2e/browser.test.js)
  drives Firefox without a window through
  [e2e/browser.js](../../game/e2e/browser.js), which needs no package. It opens
  every page by click and by address and checks that nothing disappears
  afterwards. Where htmx puts an answer cannot be tested without a browser.
  Without Firefox these tests are skipped.
- **Speed is a setting.** Tests run the same workflows with waits of
  milliseconds, not other code.
- **Kill it.** [e2e/restart.test.js](../../game/e2e/restart.test.js) ends the
  server with `SIGKILL` three times during a battle, and then counts every
  ship.
- **Last, ask what failed.** `GET /api/invocations/<tenant>?status=failed`
  must be empty at the end of each file. This finds errors that a retry hid.

## LNS administration and IoT per tenant

| Need | Pattern | Model |
| --- | --- | --- |
| Admin pages of the platform | A router in the `_default` tenant that calls `tagline:lns-admin` | `loadView`, `order`, `Live` in `game/`; [platform-admin](../../web/functions/platform-admin/README.md) |
| Pages of a tenant for its own devices | A `--public` router with accounts in the tenant, and `tagline:lns` | Accounts, sessions and CSRF |
| Latest state of each device | One document per device, written in a transaction by the function that gets the uplinks | A planet |
| "Device is silent" alarm | A workflow that waits for the deadline, as below | `game-queue` |
| Operators online, or a live view being watched | `streamSubscribers("site-*")` | `game-presence` |
| Live values | A signal on `stream:site-<id>`, granted as `stream:site-*` | `player-<id>` |
| Alarm messages | A document trigger on `alarms:create` | `game-notify` |
| Create a gateway or tenant in several systems | A workflow with one task per system, `retry`, and `catch` to undo | `game-mission` |
| Fleet overview, daily figures | A cron worker that writes one document | `game-leaderboard` |
| Work that stopped | A schedule that looks for an overdue `dueAt` | `game-world-tick` |

Isolation comes from the tenant: its documents, secrets, streams and limits
are apart from those of others, and a function cannot name another tenant.
Only functions in `_default` can use `tagline:lns-admin`.

**Calls to the LNS are not part of a transaction.** Write what is wanted into a
document and start a workflow in the same transaction. A task then makes the
call, and writes the outcome. The call may be repeated, so give it an id that
stays the same: `submitIntent()` takes an operation ID for this.

### Example: a device that falls silent

Each report puts the deadline off. The workflow does not hear of that; when
its time is up, it looks, and waits again if the device has reported since.
A device that reports every minute thus costs one step per deadline, not one
workflow per report.

```js
// device-seen.js, invoked with each report: { device, at, values }
import { randomUUID } from "tagline:crypto";
import { transaction } from "tagline:data";
import { start } from "tagline:workflow";

const SILENT_MS = 15 * 60_000;

export function handler({ device, at, values }) {
    return transaction((tx) => {
        const known = tx.db.get("devices", device)?.data;
        // Reports may arrive twice, or in another order than they were sent.
        if (known && at <= known.seenAt) return { stored: false };
        const until = at + SILENT_MS;
        let run = known?.run;
        if (!known?.online) {
            run = randomUUID();
            start("device-watch", { device, until }, { runId: run });
        }
        tx.db.set("devices", device, { online: true, seenAt: at, until, values, run });
        tx.publish("stream:devices", "device", device);
        return { stored: true };
    });
}
```

```js
// device-watch.js, the workflow's task
import { transaction } from "tagline:data";

export function handler({ device }, context) {
    return transaction((tx) => {
        const known = tx.db.get("devices", device)?.data;
        if (!known?.online || known.run !== context.workflow.runId) return null;
        if (known.until > Date.now()) return known.until;
        tx.db.set("devices", device, { ...known, online: false });
        tx.db.set("alarms", `${device}-silent-${known.seenAt}`, { device, since: known.seenAt });
        tx.publish("stream:devices", "device", device);
        return null;
    });
}
```

The workflow `device-watch.json` is `game-queue` from [above](#workflows) with
`"function": "device-watch"`.

```sh
tagline-fn deploy acme device-watch device-watch.js --no-trigger \
    --documents devices=rw --documents alarms=rw --publish stream:devices
tagline-fn workflow deploy acme device-watch device-watch.json
tagline-fn deploy acme device-seen device-seen.js --http \
    --documents devices=rw --publish stream:devices --workflow device-watch
```

An uplink of the LNS has another shape. `isUplinkEvent` and `metricPoint` of
`tagline:lns` turn it into device, time and values, as
[lns-payload-stream.js](../../functions/examples/lns-payload-stream.js) does.

### What is missing for it today

- **Downlinks.** `tagline:lns` can list gateways and devices and read events
  ([sdk/js](../../sdk/js/README.md#in-a-function)). It cannot send a command to
  a device or change one. Tenant pages that do so need new methods in
  `src/app/functions/lns_rpc_dispatcher.zig`.
- **Roles.** The platform knows the admin login and nothing else. Users of a
  tenant and what each may do are up to the application, as accounts are in
  the game.
- **Many readings.** Every stream event is a row in the tenant's outbox, kept
  for 24 hours. For devices that report often, publish a signal per site every
  few seconds from a schedule, not one event per reading.
- **History.** Documents are not a time series store. Keep the latest state
  and rolled-up figures in documents, and delete old readings with a schedule,
  as `game-world-tick` deletes old reports.
