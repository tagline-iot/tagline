# uv

The libuv layer for tagline. It owns the libuv build, the C shim for TCP and
TLS (OpenSSL), and the one Zig binding that everything on an event loop uses.

```sh
cd uv
zig build test
```

The package exports the `uv` module. Importing it also links libuv and, when
TLS is on, OpenSSL:

- `Loop`, with `Timer`, `Async`, `Signal`, `Idle` and `Poll`;
- `Tcp` and `TcpListener` (`listenTcp`), with TLS through `TlsServer`;
- `Stream`, for Unix sockets and stdin, and `Udp`;
- `async_core`: a task queue, promises, streams, semaphores, cancellation and
  clocks for callback code on one thread, with a mock clock for tests;
- `runtime.Runtime`: runs those tasks and timers on a `Loop`;
- `stdin.Watcher`: reports when stdin ends, for processes whose parent stops
  them by closing it.

TLS is built in when `pkg-config` finds OpenSSL; `-Dopenssl=false` leaves it
out. The translated C headers are private to the module, so other code cannot
call libuv directly: add a missing operation to `src/root.zig`.

The package has no application, logging, or protocol dependencies.
