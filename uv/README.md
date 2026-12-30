# uv

The libuv layer for tagline. It owns the libuv build, the C shim for TCP and
TLS (OpenSSL), and the one Zig binding that everything on an event loop uses.

```sh
cd uv
zig build test
```

The package exports the `uv` module. Importing it also links libuv and, when
TLS is on, OpenSSL:

- `Loop`, with `Timer`, `Async`, `Signal` and `Idle`;
- `Tcp`, every TCP connection (accepted, or `open` and `connect`), and
  `TcpListener` (`listenTcp`, or `listenTcpDeferred` for a server that
  accepts when it has room), with TLS through `TlsServer`;
- `Stream`, for Unix sockets and stdin, and `Udp`;
- `runtime.Runtime`: runs the task queue and timers of the `async` package
  (`../async`) on a `Loop`;
- `Socket` and `BlockingTcp`, for code without a loop of its own;
- `stdin.Watcher`: reports when stdin ends, for processes whose parent stops
  them by closing it.

Every fallible call returns `uv.Error`, which names libuv's failures
(`ConnectionRefused`, `AddressInUse`, `TimedOut`, ...).

TLS is built in when `pkg-config` finds OpenSSL; `-Dopenssl=false` leaves it
out. The translated C headers are private to the module, so other code cannot
call libuv directly: add a missing operation to `src/root.zig`.

The package has no application, logging, or protocol dependencies. System
calls that need no loop (processes, bare sockets, files, random bytes,
ignoring SIGPIPE) are in the `os` package (`../os`).

## How it works

The notes at the top of `src/root.zig` give the conventions every handle
follows. These are the ones to know first.

### The loop

Handles are opened on a `Loop` and used only on the thread that runs it;
`Async.send` is the one call that any thread may make.

```zig
var loop_memory: uv.Loop.Memory = undefined;
const loop = try uv.Loop.init(&loop_memory);
// Open handles here.
loop.run(.default); // returns when no handle is active
try loop.close(); // fails while a handle is open
```

The examples below open their handles on this `loop`.

### Callbacks and owners

A call that takes a callback takes its owner just before it: a pointer that
the callback gets back with its type, so no callback casts. The handle
comes next, then how the operation ended: an `Error!void`, a
`uv.ReadResult` (`data`, `end` or `failed`) or a `uv.Udp.Received`.

A `Stream`, `Udp`, `Timer`, `Idle`, `Async` or `Signal` has one owner for all
its callbacks. Each callback of a `Tcp` or `TcpListener`, and each write,
send or connect request, can have its own.

### Handles and their memory

A handle such as `uv.Timer` is a small value that holds a pointer: pass and
store it by value. `uv.Timer.Memory` is what it points to, the C struct in
which libuv keeps the timer's state. libuv does not allocate that struct, so
the owner provides it, usually as a field:

```zig
const Ticker = struct {
    timer_memory: uv.Timer.Memory = undefined, // filled in by init
    ticks: u32 = 0,

    fn onTick(self: *Ticker, timer: uv.Timer) void {
        self.ticks += 1;
        if (self.ticks == 3) timer.close();
    }
};
```

```zig
var ticker: Ticker = .{};
const timer = try uv.Timer.init(&ticker.timer_memory, loop);
timer.start(10, 100, &ticker, Ticker.onTick); // after 10 ms, then every 100 ms
```

The loop keeps pointers to this memory, so it must not move or be freed from
`init` until the handle has closed. Who provides it depends on the handle:

| Handle | Memory | Release |
| --- | --- | --- |
| `Loop`, `Stream`, `Udp`, `Idle`, `Signal` | the caller's `Memory` | `close` |
| `Timer`, `Async` from `init` | the caller's `Memory` | `close` |
| `Timer`, `Async` from `create` | allocated by `create` | `destroy` |
| `Tcp`, `TcpListener` | owned by the C shim | `close` |

`WriteRequest`, `ConnectRequest`, `SendRequest` and `WorkRequest` are the
memory of one operation. They must stay valid until its callback runs.

### Closing

`close()` only starts closing: libuv releases the handle on a later turn of
the loop. An owner that holds a handle's memory is freed in the callback of
`closeThen`, never right after `close()`:

```zig
const Session = struct {
    allocator: std.mem.Allocator,
    timer_memory: uv.Timer.Memory = undefined,

    fn start(allocator: std.mem.Allocator, loop: uv.Loop) !void {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator };
        const timer = try uv.Timer.init(&self.timer_memory, loop);
        timer.start(50, 0, self, onExpired);
    }

    fn onExpired(self: *Session, timer: uv.Timer) void {
        timer.closeThen(self, onClosed);
    }

    fn onClosed(self: *Session, _: uv.Timer) void {
        self.allocator.destroy(self);
    }
};
```

## Examples

libuv writes with plain `write`: call `os.process.ignoreBrokenPipe()` once at
startup, or a write to a connection that its peer closed can end the process.

### TCP server

```zig
const EchoServer = struct {
    fn onAccept(self: *EchoServer, tcp: uv.Tcp) void {
        tcp.readStart(self, onRead) catch tcp.close();
    }

    fn onRead(_: *EchoServer, tcp: uv.Tcp, result: uv.ReadResult) void {
        switch (result) {
            .data => |bytes| tcp.write(bytes) catch tcp.close(), // copies bytes
            .end, .failed => tcp.close(),
        }
    }
};
```

```zig
var server: EchoServer = .{};
const listener = try uv.listenTcp(loop, "127.0.0.1", 0, 128, null, &server, EchoServer.onAccept);
const port = try listener.port(); // the port the system picked for 0
```

For TLS, pass a `uv.TlsServer` in place of `null`. To limit the number of
clients, use `listenTcpDeferred`: clients wait in the backlog until the
server takes them with `accept`.

### TCP client

```zig
const Client = struct {
    fn onConnected(self: *Client, tcp: uv.Tcp, result: uv.Error!void) void {
        result catch return tcp.close(); // such as error.ConnectionRefused
        tcp.readStart(self, onRead) catch return tcp.close();
        tcp.write("ping") catch tcp.close();
    }

    fn onRead(_: *Client, tcp: uv.Tcp, result: uv.ReadResult) void {
        switch (result) {
            // The bytes are valid only during the callback.
            .data => |bytes| std.debug.print("received {s}\n", .{bytes}),
            .end, .failed => {},
        }
        tcp.close();
    }
};
```

```zig
var client: Client = .{};
const tcp = try uv.Tcp.open(loop);
try tcp.connect(.{ .ip4 = .loopback(port) }, &client, Client.onConnected);
```

TCP is a stream: one read may bring part of a message or several. A real
protocol collects the bytes until it has a whole message.

### UDP

```zig
const Pong = struct {
    udp_memory: uv.Udp.Memory = undefined,
    buffer: [2048]u8 = undefined,

    fn alloc(self: *Pong, _: uv.Udp, _: usize) ?[]u8 {
        return &self.buffer;
    }

    fn onReceive(_: *Pong, udp: uv.Udp, _: []u8, received: uv.Udp.Received) void {
        switch (received) {
            .datagram => |d| if (std.mem.eql(u8, d.data, "ping"))
                udp.trySend(d.sender, "pong") catch {},
            .nothing => {},
            .failed => udp.close(),
        }
    }
};
```

```zig
var pong: Pong = .{};
const udp = try uv.Udp.init(&pong.udp_memory, loop);
try udp.bind(try uv.Address.parse("127.0.0.1", 0));
try udp.recvStart(&pong, Pong.alloc, Pong.onReceive);
```

### Running jobs on the thread pool

`queueWork` runs `work` on libuv's thread pool, then `after` on the loop
thread, once for each job. Use it for work that would block the loop.

```zig
const Square = struct {
    request: uv.Loop.WorkRequest = undefined,
    input: u32,
    result: u32 = 0,

    fn work(request: *uv.Loop.WorkRequest) void { // on a pool thread
        const self: *Square = @fieldParentPtr("request", request);
        self.result = self.input * self.input;
    }

    fn after(request: *uv.Loop.WorkRequest) void { // on the loop thread
        const self: *Square = @fieldParentPtr("request", request);
        std.debug.print("{d} -> {d}\n", .{ self.input, self.result });
    }
};
```

```zig
var squares = [_]Square{ .{ .input = 2 }, .{ .input = 3 }, .{ .input = 4 } };
for (&squares) |*square| try loop.queueWork(&square.request, Square.work, Square.after);
```

Every job needs its own request, and must not move or be freed until `after`
runs. Jobs finish in any order. The pool has 4 threads by default, so long
jobs hold up the others.

### Waking the loop from another thread

Several calls of `send` may arrive as one callback, so keep the data itself
in shared state and use `send` only to announce it.

```zig
const Job = struct {
    result: std.atomic.Value(u32) = .init(0),

    fn work(self: *Job, wake: uv.Async) void { // on the worker thread
        self.result.store(42, .release);
        wake.send();
    }

    fn onWake(self: *Job, wake: uv.Async) void { // on the loop thread
        std.debug.print("result {d}\n", .{self.result.load(.acquire)});
        wake.destroy();
    }
};
```

```zig
var job: Job = .{};
const wake = try uv.Async.create(allocator, loop, &job, Job.onWake);
const thread = try std.Thread.spawn(.{}, Job.work, .{ &job, wake });
defer thread.join();
```

Destroy an `Async` only when no thread can still call `send` on it. Here the
one `send` has already happened when `onWake` runs. With several workers, one
may have published its result but not yet called `send`: join them all before
`destroy`.

### Stopping on a signal

A started `Signal` keeps the loop running. Once the callback has closed the
last handles, `loop.run` returns.

```zig
const App = struct {
    signal_memory: uv.Signal.Memory = undefined,
    listener: uv.TcpListener,

    fn onSignal(self: *App, signal: uv.Signal, _: std.posix.SIG) void {
        self.listener.close();
        signal.close();
    }
};
```

```zig
var app: App = .{ .listener = listener };
const signal = try uv.Signal.init(&app.signal_memory, loop);
try signal.start(.TERM, &app, App.onSignal);
```

### Without a loop

`BlockingTcp` is for a thread that may wait, such as a worker. It runs a
private loop, so never use it on a thread that runs another loop's callbacks.

```zig
fn ask(allocator: std.mem.Allocator, port: u16, buffer: []u8) ![]const u8 {
    const tcp = try uv.BlockingTcp.connect(allocator, "localhost", port, 1_000);
    defer tcp.close();

    try tcp.send("ping", 1_000);
    const len = try tcp.receive(buffer, 1_000) orelse return error.TimedOut;
    return buffer[0..len];
}
```

`Socket` is a socket that its owner reads and writes by hand without
waiting, as test peers do.

For tasks, promises and sleeps on a loop, see `runtime.Runtime` and the test
in `src/runtime.zig`.
