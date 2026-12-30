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
- `Tcp` and `TcpListener` (`listenTcp`), with TLS through `TlsServer`;
- `Stream`, for Unix sockets and stdin, and `Udp`;
- `runtime.Runtime`: runs the task queue and timers of the `async` package
  (`../async`) on a `Loop`;
- `Socket` and `BlockingTcp`, for code without a loop of its own;
- `stdin.Watcher`: reports when stdin ends, for processes whose parent stops
  them by closing it.

Every fallible call returns `uv.Error`, which names libuv's failures
(`ConnectionRefused`, `AddressInUse`, `TimedOut`, ...). A callback learns
how its operation ended from its last argument: an `Error!void`, a
`uv.ReadResult` (`data`, `end` or `failed`) or a `uv.Udp.Received`. Handles are small values, passed and stored by value; the notes at the
top of `src/root.zig` give the conventions every handle follows.

TLS is built in when `pkg-config` finds OpenSSL; `-Dopenssl=false` leaves it
out. The translated C headers are private to the module, so other code cannot
call libuv directly: add a missing operation to `src/root.zig`.

The package has no application, logging, or protocol dependencies. System
calls that need no loop (processes, bare sockets, files, random bytes,
ignoring SIGPIPE) are in the `os` package (`../os`).
