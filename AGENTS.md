# Implementation guide

This package is split into two layers:

```text
src/lib/      Reusable infrastructure: database, HTTP transport, UDP transport
src/app/      Application policy: migrations, repositories, routes, web and LoRa handlers
src/          App entry point
```

Keep protocol and business decisions out of `src/lib`. The future Lua/ZeroMQ
actor implementation should use the same boundaries: lib owns resources and
callbacks; application modules decide what a message means.

## Database and migrations

Use `lib/db.zig` from repositories and migrations. Application code must not
depend on SQLite C types or `storage.zig`.

```zig
const db_mod = @import("lib/db.zig");

const Db = db_mod.Db;

pub fn migrate(db: *Db) !void {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();

    try tx.exec("CREATE TABLE example (id INTEGER PRIMARY KEY, name TEXT NOT NULL);");
    try transaction.commit();
}
```

The application runs [src/app/migrations.zig](src/app/migrations.zig) during
`App.init`. Add schema changes there, not in `lib/db` or a concrete database
implementation. The current migration owns only `users` and `user_scopes`.

### Repository pattern

Repositories receive `*Db` and own SQL only for their aggregate. Lock a group
of statements that must observe a consistent connection state; release the
lock with `defer`.

```zig
const db_mod = @import("../lib/db.zig");

pub const Repository = struct {
    db: *db_mod.Db,

    pub fn init(db: *db_mod.Db) Repository {
        return .{ .db = db };
    }

    pub fn exists(self: Repository, name: []const u8) !bool {
        self.db.lock();
        defer self.db.unlock();

        const stmt = try self.db.prepare("SELECT 1 FROM users WHERE name = ?;");
        defer stmt.deinit();
        stmt.bindText(1, name);
        return stmt.step() == .row;
    }
};
```

For multiple writes, prefer `beginTransaction()` over manually issuing
`BEGIN`/`COMMIT`. Use the transaction's `db()` as the repository input.

The existing reference implementation is
[src/app/repository/impl/users_repository.zig](src/app/repository/impl/users_repository.zig).

## HTTP handlers and routes

HTTP transport lives in `src/lib/http`. Application handlers live in
`src/app/http`; they receive a `*lib/http/context.Context` and use services made
available through `ctx.services`.

For a small request handler, use the helper in [src/app/http/handler.zig](src/app/http/handler.zig):

```zig
const context = @import("../../lib/http/context.zig");
const handler = @import("../handler.zig");

const Health = handler.requestInterface(struct {
    pub fn handle(ctx: *context.Context) !void {
        ctx.res.setText(.ok, "ok\n");
    }
});

pub const handle = Health.handle;
```

For CRUD resources, follow the user handler:

1. Add a repository under `src/app/repository/impl`.
2. Add it to `lib/http/services.zig` so handlers can obtain it from
   `ctx.services`.
3. Add a handler under `src/app/http/impl`.
4. Register routes in [src/app/http/routes.zig](src/app/http/routes.zig).
5. Add endpoint metadata to `lib/http/api_metadata.zig` so it appears in
   `/openapi.json` and `/docs`.

Routes choose their own middleware. Health, OpenAPI, and Swagger routes are
public; user-management routes use the `auth` middleware.

### Injecting the dispatcher

`lib/http/server.zig` intentionally does not import application routes. The
application composition root builds the dispatcher and passes it to the HTTP
listener:

```zig
const http_mod = @import("lib/http/server.zig");
const routes_mod = @import("app/http/routes.zig");

var http_listener = http_mod.Listener.init(
    app,
    loop,
    runtime_config,
    &routes_mod.dispatcher,
);
defer http_listener.deinit();
```

Keep this dependency direction: lib accepts behavior; `src/app/server.zig`
selects the behavior.

## Asynchronous UDP

`src/lib/udp.zig` is the reusable UDP API. `Listener` owns the libuv socket,
bind, receive-buffer allocation, and async send lifecycle. Its handler is
called with a borrowed datagram; `Datagram.data` is valid only for the duration
of that callback.

```zig
const udp = @import("lib/udp.zig");

fn handleDatagram(listener: *udp.Listener, datagram: udp.Datagram) void {
    if (!std.mem.eql(u8, datagram.data, "ping")) return;

    // send copies the data, then completes asynchronously. `null` means no
    // completion notification is required.
    listener.send(datagram.peer, "pong", null) catch {};
}

const udp_listener = try udp.Listener.init(
    allocator,
    loop,
    "0.0.0.0",
    1700,
    handleDatagram,
);
defer udp_listener.deinit();
```

Pass a completion callback instead of `null` when the application needs to
record delivery status:

```zig
fn onSent(status: udp.SendStatus) void {
    switch (status) {
        .sent => {},
        .failed => |code| _ = code,
    }
}
```

The current [src/app/lorawan/handler.zig](src/app/lorawan/handler.zig) is deliberately just
a `pingPong` callback. It is an example of the intended Lua actor boundary:
translate an incoming datagram into an actor message, and send an actor result
through `listener.send`.

### Actor ownership

[src/lib/actor/actor.zig](src/lib/actor/actor.zig) provides the ZeroMQ-backed
actor boundary used by uplink/downlink workers. `actor.System` starts actors
with `spawn`, addresses them with a `Pid`, and transports bounded, copied
envelopes containing a mandatory `tenant_id`. Each actor owns its PULL socket;
senders create their own PUSH socket, so ZeroMQ sockets are never shared across
threads. The callback is application policy: it may own a tenant SQLite
connection, decode LoRaWAN messages, or forward a committed outbox event, but
the lib runtime does none of those things. Preserve `message_id` on retries.

## Ownership and lifecycle

Use these pairs consistently:

| Resource | Construct | Release |
| --- | --- | --- |
| database | `sqlite.create(...)` | `db.destroy()` |
| HTTP listener | `http.Listener.init(...)` | `listener.deinit()` |
| UDP listener | `udp.Listener.init(...)` | `listener.deinit()` |
| statement | `db.prepare(...)` | `stmt.deinit()` |
| transaction | `db.beginTransaction()` | `commit()` or `rollback()` |

Always establish cleanup with `defer` or `errdefer` immediately after a
successful allocation or initialization.

## Verification

Use the Makefile target for the complete local check. It runs formatting,
builds the executable, and runs all tests using the package's configured Zig
caches:

```sh
make tagline-host-ci
```

For the test suite alone:

```sh
make tagline-host-test
```

<!-- dokku:begin: written by `dokku --install-skill`; edits between these markers are replaced -->
## Project documentation: dokku

This project keeps what it knows in Markdown under `docs/`, laid out and checked by dokku. The `dokku` skill has the commands.

- Start at `docs/README.md`, then the memory index `docs/memory/README.md`. Open only the notes and documents the task needs: `/Users/viktornareiko/Code/side/dokku/target/release/dokku search <words>` (MCP `docs_search`) finds matching sections without reading whole files.
- Write back what you learn that the code and `git log` cannot show: a gotcha or a user's preference as a memory note (`/Users/viktornareiko/Code/side/dokku/target/release/dokku memory add`), a decision as an ADR (`/Users/viktornareiko/Code/side/dokku/target/release/dokku adr new`), progress in `docs/plans/`. Update or forget a note you find wrong. Never record secrets.
- Put a new document in the folder for its kind (architecture, guides, reference, plans), then run `/Users/viktornareiko/Code/side/dokku/target/release/dokku nav`.
- Before you call a change done, run `/Users/viktornareiko/Code/side/dokku/target/release/dokku check`; it must pass.
- Documents also feed a book for people (`/Users/viktornareiko/Code/side/dokku/target/release/dokku book`): keep agent-only instructions between `<!-- agents-only:start -->` and `<!-- agents-only:end -->`, and never edit `book/src` by hand.
- To tidy an existing docs folder, run `/Users/viktornareiko/Code/side/dokku/target/release/dokku reorganize` and show the plan. Apply it (`--apply`) only when asked.
<!-- dokku:end -->

<!-- slicer:start -->
<!-- Generated by slicer 0.1.0. Rerun `slicer install-skill` to update this block; edits inside it are replaced. -->

## Implementation slices (slicer)

This project implements features, fixes, and refactors as **slices**: one bounded change at a time, run by `slicer` through fresh, independent agent sessions:

```text
planning -> coding -> independent testing -> architecture review
              ^                                     |
              +---------- correction pass ----------+
```

slicer: `/Users/viktornareiko/Code/side/slicer/target/release/slicer`. The `slicer` skill has the commands; the slicer MCP tools (`start_slice`, `slice_status`, `read_handoff`, ...) do the same when connected.

### When you are asked to implement something

- Use the `slicer` skill for any implementation work that changes behavior: a feature, a fix, a refactor. Answer questions, review code, and make trivial edits (a typo, a comment) directly.
- Agree the slice with the user first: a short id (lowercase words joined by hyphens), a one-sentence objective, and the requirement references. Split work too big for one review into several slices; `slicer queue` runs them in order.
- Check where you are before starting: `git branch --show-current` and `git worktree list`. On a feature branch or in a linked worktree, ask the user whether to start a new branch from the base branch or to work in the existing one, and pass `--feature-branch new` or `--feature-branch existing`. Never choose for them.
- Start slices in the background (`--detach`); a slice takes minutes to hours. You are not told when it ends: right after starting it, run `slicer wait <slice>` as a background command (MCP `wait_for_slices`), which returns, and wakes you, when it finishes or needs you; then answer, or read the handoffs and report. Never leave the user to ask how it went. `slicer serve --detach --open` shows every slice live in the browser. A slice that seems stuck: see what its session is doing first (`slicer attach <slice> --no-follow`, MCP `attach_session`), then `slicer restart <slice>`; `slicer reset <slice>` wipes its run only when the user asks. To pass a correction or a user's change to a running claude session, `slicer say <slice> <message>` (MCP `send_message`); a session's question to its owner (`ask_owner`) is answered with `slicer reply <slice> <id> <answer>` (MCP `answer_question`), after asking the user unless their instructions settle it.
- A background role session that needs a permission waits for you: `slicer status` shows `WAITING FOR PERMISSION` (MCP: `pending_permissions`). Allow what is plainly the slice's own work in its checkout; ask the user about anything else, and never allow anything destructive or outside the slice without them.
- Report what the handoffs say, with their evidence; never claim a check a handoff does not show. A plan waiting for approval (`awaiting_approval`) is the user's to approve: show it, and run `slicer approve` only when they say so.
- Never merge, rebase, or push a slice's branch, and never remove its worktree. A passed slice waits for the user's review.
- Do not edit files in a slice's checkout while it runs: only its current role session edits.

### When you are a role session

A prompt that starts with `Act as the <role> role in implementation slice` makes you one role of one slice. Then:

- Follow the role contract in that prompt over anything here. Edit only what your role may: slicer checks which files each role changed (testing may change only tests; planning and the architecture review only the slice plan and their own handoff; no role another role's handoff).
- Write your handoff where the prompt says. Its first line is exactly `RESULT: pass`, `RESULT: changes_requested`, or `RESULT: blocked`, followed by `## Session`, `## Changed paths`, `## Requirement mapping`, `## Commands and results`, `## Findings`, `## Limitations`, and `## Next handoff`.
- Never report a check as passed that you did not run and observe in this session.
- Releasing, tagging, pushing, and deploying are never part of a slice. When one repository needs another's unreleased change, link the local checkout (a Go `replace ... => ../<repository>`, an npm `file:` link), build and test against it, and list releasing it as a pre-merge step under Limitations. Do not block or request changes over that link, or over failures that were there before the slice.

### This project

- Slices: `docs/implementation/slices/<slice-id>/` holds `slice.md`, one handoff per role (`PLANNING_HANDOFF.md`, `CODING_HANDOFF.md`, `TESTING_HANDOFF.md`, `ARCHITECTURE_HANDOFF.md`), and the reports slicer writes (`GATES.md`, `CRAP_GATE.md`, `SCOPE.md`).
- Checkout: branch `feat/<slice-id>` in this checkout, from a clean main or master. Do not create worktrees for a slice.
- Role sessions: `codex`, each stopped after 7200s and started again up to 1 time(s) when it crashes; at most 2 pass(es); verdict `strict`.
- Planning: a planning session fills in the slice plan before the first coding pass, then coding starts. A proposed split stops the run (exit 5) for the user to decide.
- Scope check: slicer checks which files each role changed. Testing may change only tests, the review only the slice plan and its handoff, and no role another role's handoff; a violation returns the slice to coding with `SCOPE.md`.
- crapper gate: when the project uses crapper. The architecture review runs `crapper --diff --fail-on-regression --format json --quiet` on the slice's change, and slicer runs it again after every review; a failing gate (exit 2) returns the slice to coding with `CRAP_GATE.md`.
- docs gate (dokku): when the project uses dokku. The coding role keeps the project's docs true, the architecture review runs `dokku check --format json`, and slicer runs it again after every review; a failing gate (exit 1) returns the slice to coding with `DOCS_GATE.md`.
- Gates: Tests (`cd ui && npm test`), Focused behavior.
- slicer runs the gates that have a command right after the testing role; a failing gate returns the slice to coding with `GATES.md` and skips that pass's review.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer status` lists the slices; `/Users/viktornareiko/Code/side/slicer/target/release/slicer report <slice> --open` shows one slice's whole run.
<!-- slicer:end -->
