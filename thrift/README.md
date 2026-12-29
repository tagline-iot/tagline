# thrift

Apache Thrift for tagline: the binary protocol, a framed transport on the
libuv loop, and a code generator that turns IDL files into Zig.

```sh
cd thrift
zig build test
```

The `thrift` module exports:

- `wire`: the binary protocol, framing, and RPC dispatch and routing;
- `transport`: servers and clients over Unix sockets, TCP and TLS;
- `idl`: the parser, validation and compatibility checks for the IDL subset.

`zig build` also installs two programs:

- `thrift_gen` generates code and compares IDL versions:

  ```sh
  thrift_gen zig --out DIR FILE.thrift ...
  thrift_gen compat OLD_DIR NEW_DIR
  ```

- `thrift_interop_server` serves the test IDL to other Thrift
  implementations.

Each generated file has a `Define(wire, imports)` function: pass it
`thrift.wire` and the bound modules of the files it includes.

The API contract itself is in `tagline-idl`; this package knows nothing about
it. It depends on `compat`, `os`, `async` and `uv`; `thrift_gen` needs only
`compat`.
