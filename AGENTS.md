# Implementation guide

This package is split into two layers:

```text
src/lib/      Reusable infrastructure: database, HTTP transport, UDP transport
src/app/      Application policy: migrations, repositories, routes, web and LoRa handlers
src/          App entry point
```

Keep protocol and business decisions out of `src/lib`. Lib owns resources
and callbacks; application modules decide what a message means.

Code that needs neither layer lives in packages at the repository root, each
with its own `zig build test`: `lorawan`, `compat`, `argv`, `thrift`,
`thrift-uv`, `uv`, `os`, `async`, `dbstore`, `kvstore`, `quickjs` and
`functions`. Import them by name, such as `@import("lorawan")`.

`argv` is the command-line parser of the executables (a port of OCaml's
Cmdliner): `tagline serve`, `tagline lns …`, `tagline lorawan …` and
`tagline-lns-join` declare an `argv.Command` and get the same help pages, usage
errors and exit codes (124 usage, 125 internal). Use it for any new
command-line entry point. [src/app/cli.zig](src/app/cli.zig) is the `tagline`
command tree; bare `tagline` runs `serve`. Each `serve` option falls back to
its `TAGLINE_*` variable (`Opt.env`, read through `argv.parseEnv`). Secrets
(passwords, API keys) get no option and are read with `Matches.envValue`, so
they never appear in a process listing. Add a new server setting to
`serve_options` in [src/app/config.zig](src/app/config.zig).

### LoRaWAN

The `lorawan` package holds the protocol: frames, cryptography, regional
parameters, and the Semtech UDP and Basic Station messages. It is pure code.
Keep sockets, the event loop, storage and logging out of it: the UDP listener
is in `src/lib/gwmp`, and network server policy in `src/app/lns`.

`compat` holds what `lorawan` and the app share: `Result`, for errors that
carry data, and the formatting and parsing of the OCaml original.

Return a Zig error union (`Failure!Success`) when the error is only a name.
Zig errors cannot hold a value, so use `Result(Success, Failure)` only when a
caller needs data from the failure, such as the field that was invalid.

### Thrift and the API contract

`idl/` is the API contract: Thrift IDL, its docs and the conformance vectors,
with no code. Follow [idl/AGENTS.md](idl/AGENTS.md) when you change it, and run
`make tagline-idl-check`.

`thrift/` is a library that is published on its own: the wire format and RPC
dispatch (`thrift.wire`), the IDL parser and the code generator. Keep it free
of dependencies and of anything specific to tagline, and update its
[README](thrift/README.md) with its API. `thrift-uv/` (`@import("thrift_uv")`)
is its transport on `uv`. Services and handlers stay in `src/app/lns`.

`wire.Result` is a different type from `compat.Result`. Code that hands a
result to `thrift` or `thrift_uv` uses `wire.Result`.

Every build generates the Zig code of the contract, so an IDL edit needs no
extra step and generated code is never committed. `make tagline-idl-gen`
writes the same code to `output/idl` for reading. To add an IDL file, list it
in `idl_files` in [build.zig](build.zig) and bind it with
`Define(@import("thrift").wire, …)`, as
[src/app/lns/rpc/common.zig](src/app/lns/rpc/common.zig) does.

`sdk/js` is the JavaScript SDK of the contract, and the only source of the
`tagline:lns` modules of functions. Its build generates `contract.js` from
`idl/`; run `make tagline-sdk-js-test` after an IDL change. Its
[README](sdk/js/README.md) lists the changes that need SDK code.

### Functions and the game

`game/` is a whole application on functions, and the example to follow for
new pages and workflows: read
[Building an application on functions](docs/reference/functions-application-patterns.md)
first. After a change to the function runtime, the outbox relay, workflows or
streams, also run `make tagline-game-e2e`; `make tagline-game-bench` shows
what the change did to latency. JavaScript in `game/` is run and tested with
bun.

### Releasing thrift

To release `thrift`, set `.version` in `thrift/build.zig.zon`, commit, and run
`make tagline-thrift-package`. It writes `output/thrift-<version>.tar.gz`,
which `zig fetch` accepts from any URL. Never change `.name` or
`.fingerprint`: they identify the package.

## Database and migrations

The `dbstore` package (`dbstore/` at the repository root) owns the SQLite
build and its C API, which stays private to it, as libuv's does in `uv`.
Everything else uses `@import("dbstore")`: `Connection`, `Statement`,
`ResultCode`, and the lockable `Db`/`Transaction` that the app, `kvstore` and
the LNS storage share. Never call SQLite's C API elsewhere; if an operation is
missing, add a wrapper to `dbstore`.

Use `lib/db.zig` from repositories and migrations: it re-exports `Db`,
`Statement` and `Transaction` and opens databases that log failed statements.
Statement binds return errors: call them with `try`.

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

## libuv

The `uv` package (`uv/` at the repository root) owns the libuv build, the
TCP/TLS shim and the wrapper, [uv/src/root.zig](uv/src/root.zig). It is the
only code that can call libuv; its C headers are private. Everything else uses
`@import("uv")`, takes a `uv.Loop` and uses its types: `Tcp`/`TcpListener` (all TCP, TLS included), `Stream`
(Unix sockets, stdin), `Udp`, `Timer`, `Async`, `Signal`, `Idle`. If an
operation is missing, add it there. Code without a loop of its own uses
`uv.BlockingTcp` (a client that waits for each call) or `uv.Socket` (a
socket read and written without waiting, as test peers do).

`uv.runtime` runs the `async` package (task queue, promises, streams,
semaphores, cancellation, clocks) on a loop. `async` itself is plain Zig
with no libuv: the Thrift transport and the LNS import it as
`@import("async")`, and tests drive it with its `MockClock`.

`Timer.create`/`Async.create` own their handle memory and release it with
`destroy`, also after their owner is gone. `X.init(&memory, loop)` uses the
owner's memory, which must outlive the close callback.

The listeners of `lns serve` (metrics, station, RPC) live in
`src/app/lns/listeners` and build on the same `uv` package, `lib/tcp.zig` and
Thrift transport as the HTTP and MQTT listeners.

## Operating-system calls

The `os` package (`os/` at the repository root) holds the system calls an
event loop's handles do not cover. It needs no libuv, so the functions
sandbox depends on it alone.

- `os.socket` works on bare socket descriptors: a datagram socket bound and
  kept for several loops, inspecting an inherited socket, Unix datagrams,
  socket pairs. Open no socket with `std.c` elsewhere.
- `os.process` has the raw Linux calls the functions sandbox makes (fork
  and exec, limits, namespaces, seccomp): no libc, so they are safe after
  `fork` and are the calls a seccomp filter sees. It also has the process
  identity (`pid`, `uid`), the environment (`getenv`, `setenv`, `environ`),
  the working directory (`cwd`), child processes and descriptor copies.
- `os.fs` is for files (below); `os.randomBytes` gives random bytes.

If an operation is missing, add it there.

### Files

`os.fs` ([os/src/fs.zig](os/src/fs.zig)) is the only code that makes
file-system system calls. Use it, not `std.c`, to open, create, read, write, stat, chmod,
link, rename and remove files and directories. It covers what `std.Io.Dir`
does not: the owner of a file, exact creation modes, refusing symlinks, and
`fsync` on a directory. Errors are named Zig errors; `fs.errnoOf` gives the
code back for messages that need it. If an operation is missing, add it
there. Tests may use `std.testing.tmpDir`.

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

The platform server opens no UDP socket. LoRaWAN gateways reach the LNS
process (`tagline lns serve`), whose GWMP listener in `src/lib/gwmp` builds on
`udp.Socket`; the platform talks to the LNS over RPC.

### State on the loop thread

Code on the libuv loop thread needs no locks or messages between its parts: a
call that does not wait is atomic. Keep shared state in a plain struct with
methods that answer at once, as the LNS transmit schedule
([src/app/lns/runtime/tx_schedule.zig](src/app/lns/runtime/tx_schedule.zig))
does. Never block the loop: put blocking work on a worker that owns its
thread and completes on the loop, as the LNS store service and the functions
pool do. Where work must wait its turn on the loop, use `Stream` or
`Semaphore` of the `async` package.

## Ownership and lifecycle

Use these pairs consistently:

| Resource | Construct | Release |
| --- | --- | --- |
| database | `dbstore.create(...)` | `db.destroy()` |
| HTTP listener | `http.Listener.init(...)` | `listener.deinit()` |
| UDP listener | `udp.Listener.init(...)` | `listener.deinit()` |
| statement | `db.prepare(...)` | `stmt.deinit()` |
| transaction | `db.beginTransaction()` | `commit()` or `rollback()` |

Always establish cleanup with `defer` or `errdefer` immediately after a
successful allocation or initialization.

## Tests

Put unit tests in the file they test, after its code: they can reach its
private declarations and move with it. Keep a separate file only for tests
that span several modules or a whole process, such as the LNS startup tests
that spawn the binary, the `*_acceptance.zig` vector suites and the kvstore
crash-recovery check, and for fixtures that several test files share (for
example `test/support.zig`). Those live in a `test/` directory next to the
code; register a new one in `src/test_root.zig` or the package's root.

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

For the downlinks of the LNS alone, from a real server to a simulated gateway
(`src/app/lns/e2e`, run with bun; part of the complete check):

```sh
make tagline-lns-e2e
```
