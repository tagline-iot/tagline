# thrift-uv

Thrift servers and clients on the libuv loop: the transport for the
[thrift](../thrift/README.md) package that tagline uses. It covers Unix
sockets, TCP and TLS.

```sh
cd thrift-uv
zig build test
```

- `listenUnix`, `listenTcp`, `listenTlsTcp` open a `Listener`;
- `Server.start` serves a `Dispatch` on it: a generated `AsyncDispatcher`, a
  `wire.Rpc.AsyncRouter`, or a synchronous dispatcher through
  `Dispatch.fromSync`;
- `Client.connect` opens a client, and `Client.call` sends a request and
  reports the reply to a callback.

It is separate from `thrift` because it needs the `uv`, `async` and `os`
packages of this repository, while `thrift` is published on its own.
