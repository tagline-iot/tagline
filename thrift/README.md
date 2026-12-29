# thrift

Apache Thrift for Zig: a code generator for `.thrift` files, the binary
protocol, and RPC clients and servers. It has no dependencies, and generation
is a step of your `build.zig`, so there is no separate compiler to install.

The library turns calls into bytes and back. It opens no sockets: you connect
it to `std.Io`, libuv or anything else that moves bytes
([below](#transports)).

Requires Zig 0.17.1.

## Install

```sh
zig fetch --save <URL of a release archive>
```

This adds the package to your `build.zig.zon` as `thrift`.

## Quick start

Describe the service in `calculator.thrift`:

```thrift
enum Operation { Add = 1, Divide = 2 }

struct Work {
  1: required i32 left
  2: required i32 right
  3: required Operation operation
  4: optional string note
}

exception InvalidOperation {
  1: required string message
}

service Calculator {
  void ping()
  i32 calculate(1: required Work work) throws (1: InvalidOperation invalid)
}
```

Generate the code in `build.zig`:

```zig
const thrift = b.dependency("thrift", .{ .target = target, .optimize = optimize });
const generated = @import("thrift").generate(b, thrift, &.{b.path("calculator.thrift")});

exe.root_module.addImport("thrift", thrift.module("thrift"));
exe.root_module.addAnonymousImport("calculator_idl", .{
    .root_source_file = generated.path(b, "calculator.zig"),
});
```

Bind it to the wire format, once, in your source:

```zig
const wire = @import("thrift").wire;
const calculator = @import("calculator_idl").Define(wire, .{});
```

`calculator` now has the types, codecs and service.

[examples/calculator](examples/calculator) is a complete project with a server
and a client over TCP. Run it with `zig build run`.

## Includes

Pass every file to `generate`, included ones too, and bind them in order:

```zig
const common = @import("common_idl").Define(wire, .{});
const users = @import("users_idl").Define(wire, .{ .common = common });
```

The field name is the name of the included file without `.thrift`. File names
must be unique within one `generate` call, because the output is one flat
directory.

## Types

| Thrift | Zig |
|---|---|
| `bool`, `byte`/`i8`, `i16`, `i32`, `i64`, `double` | `bool`, `i8`, `i16`, `i32`, `i64`, `f64` |
| `string`, `binary` | `[]const u8` |
| `list<T>`, `set<T>` | `[]const T` |
| `map<K, V>` | a slice of `.{ .key, .value }` entries |
| `enum` | a non-exhaustive `enum(i32)`: numbers added by a newer peer are kept |
| `struct`, `exception` | `struct` |
| `required` field | its type |
| `optional` or unmarked field | `?T = null`; for a struct, `?*const T` |

Sets and maps are not checked for duplicates.

Each type has an encoder and a decoder:

```zig
var buffer = wire.Buffer.init(gpa);
defer buffer.deinit();
try calculator.encode_Work(&buffer, .{ .left = 7, .right = 5, .operation = .Add });

var reader = switch (wire.reader(wire.default_limits, buffer.contents())) {
    .ok => |r| r,
    .err => return error.TooLarge,
};
const work = calculator.decode_Work(&reader, arena) catch |err| switch (err) {
    error.Decode => {
        std.log.err("bad message: {any}", .{reader.failure.?});
        return err;
    },
    error.OutOfMemory => return err,
};
```

Decoded values live in the allocator you pass, which should be an arena:
nothing is freed one by one. Unknown fields are skipped; a missing `required`
field is an error.

## Servers

A handler is a struct with one function per method. It returns the result, or
one of the exceptions the method declares:

```zig
const Handler = struct {
    pub fn ping(_: *Handler, _: Allocator, _: Calculator.ping_args) !wire.Result(void, Calculator.ping_exception) {
        return .{ .ok = {} };
    }

    pub fn calculate(_: *Handler, _: Allocator, args: Calculator.calculate_args) !wire.Result(i32, Calculator.calculate_exception) {
        if (args.work.operation != .Add)
            return .{ .err = .{ .invalid = .{ .message = "only addition works" } } };
        return .{ .ok = args.work.left +% args.work.right };
    }
};

var handler: Handler = .{};
const dispatcher: Calculator.Dispatcher(Handler) = .{ .limits = wire.default_limits, .handler = &handler };
const reply = try dispatcher.dispatch().run(arena, name, request);
```

`request` and `reply` are messages without their frame. Get `name` from
`wire.Rpc.envelope(limits, request)`. An error from `run` comes from the
handler: answer it with `wire.Rpc.errorReply`, which sends no details to the
client. Unknown methods and malformed requests are answered for you. Close the
connection after a reply for which `wire.Rpc.closesConnection` is true.

To serve several services on one connection, use `wire.Rpc.Router`; clients
then pass `multiplexed = true`.

If a handler has to wait without blocking the thread, use
`Calculator.AsyncDispatcher(Handler, Call)`. Its handler functions receive a
reply object and complete it now or later, and `Call` is the request type of
your event loop. `wire.zig` documents what `Call` must provide.

## Clients

```zig
const result = try Calculator.Client.calculate(
    TransportError, // your transport's error type
    arena, // holds the request and the decoded reply
    wire.default_limits,
    transport,
    false, // true to prefix the service name, for a multiplexed server
    1, // sequence ID, checked in the reply
    .{ .work = .{ .left = 7, .right = 5, .operation = .Add } },
);
switch (result) {
    .ok => |sum| std.debug.print("{d}\n", .{sum}),
    .err => |failure| switch (failure) {
        .declared => |exception| std.debug.print("{s}\n", .{exception.invalid.message}),
        .application => {}, // the server failed or does not know the method
        .transport => {}, // your TransportError
        .decode, .invalid_reply => {}, // the reply is malformed
    },
}
```

For a transport with callbacks, use the two halves of a call,
`wire.Rpc.encodeCall` and `wire.Rpc.decodeReply`.

## Transports

A client transport is any value with this function:

```zig
pub fn call(self: Self, gpa: Allocator, request: []const u8) Allocator.Error!wire.Result([]const u8, TransportError)
```

It sends one message and returns the reply. Over a stream, messages are
framed: a 4-byte big-endian length, then the message.

- `wire.Frame.encode` adds the frame.
- `wire.Frame.checkLength` checks a length before you allocate for it.
- `wire.Frame.Decoder` takes bytes in pieces of any size and returns whole
  messages, for event loops.

The [example](examples/calculator/src/main.zig) has a blocking transport in
about 30 lines.

## Limits

Input comes from the network, so every reader is bounded. `wire.limits`
sets the largest frame, string, collection and nesting depth.
`wire.default_limits` allows 1 MiB for frames and strings, 10,000 items per
collection and a depth of 32.

## Compatibility

The library speaks the strict binary protocol over the framed transport
(`TBinaryProtocol` and `TFramedTransport` in Apache Thrift), with
`TMultiplexedProtocol` service names. The compact and JSON protocols and
unframed connections are not supported.

The generator accepts a subset of the IDL: `namespace`, `include`, `typedef`,
`enum`, `struct`, `exception` and `service`. It rejects the rest with a file,
line and column:

- `union`, `const`, `senum`, `uuid`, annotations and default values;
- service inheritance (`extends`) and `oneway` methods;
- fields without an ID and enum members without a number;
- field IDs below 1, and map keys that are not a base type or an enum.

## Command line

`zig build` in this directory installs `thrift_gen`. It does what `generate`
does, and compares two versions of an API:

```sh
thrift_gen zig --out DIR FILE.thrift ...
thrift_gen compat OLD_DIR NEW_DIR
```

`compat` prints each change that breaks existing clients or servers, such as
a removed field or a changed type, and exits with 1 if there are any. Run it
in CI against your last release.

## Development

```sh
zig build test
cd examples/calculator && zig build run
```

## License

MIT. See [LICENSE](LICENSE).
