//! Port of test/thrift_gen/interop_server.ml: the generated `Example`
//! service over the Unix-socket transport, for the Python interop oracle.
//!
//!     interop_server SOCKET     serve; prints "ready" once listening
//!     interop_server --golden   write the encoded fixture `Sample` to stdout

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("uv_c");
const wire = @import("../../../lib/thrift/wire.zig");
const transport = @import("../../../lib/thrift/transport.zig");
const uv_runtime = @import("../../../lib/async/uv_runtime.zig");
const F = @import("fixture_values.zig");
const sample = F.sample;
const Example = sample.Example;

const limits = wire.default_limits;

const Handler = struct {
    pub fn echo(_: *Handler, _: Allocator, args: Example.echo_args) !wire.Result(sample.Sample, Example.echo_exception) {
        return .{ .ok = args.value };
    }

    pub fn get(_: *Handler, _: Allocator, args: Example.get_args) !wire.Result(sample.Sample, Example.get_exception) {
        if (args.id == F.value.id) return .{ .ok = F.value };
        return .{ .err = .{ .problem = .{ .message = "unknown fixture", .code = 12 } } };
    }

    pub fn forget(_: *Handler, _: Allocator, args: Example.forget_args) !wire.Result(void, Example.forget_exception) {
        if (args.id == F.value.id) return .{ .ok = {} };
        return .{ .err = .{ .problem = .{ .message = "unknown fixture", .code = 13 } } };
    }

    pub fn ping(_: *Handler, _: Allocator, _: Example.ping_args) !wire.Result(void, Example.ping_exception) {
        return .{ .ok = {} };
    }
};

fn golden(gpa: Allocator, io: Io) !void {
    var b = wire.Buffer.init(gpa);
    defer b.deinit();
    try sample.encode_Sample(&b, F.value);
    var buf: [256]u8 = undefined;
    var out = Io.File.stdout().writer(io, &buf);
    try out.interface.writeAll(b.contents());
    try out.interface.flush();
}

fn serve(gpa: Allocator, io: Io, path: []const u8) !void {
    const loop = c.uv_default_loop() orelse return error.LoopUnavailable;
    var rt: uv_runtime.Runtime = undefined;
    try rt.init(loop);
    const listener = try transport.listenUnix(gpa, loop, path, 8);
    var buf: [16]u8 = undefined;
    var out = Io.File.stdout().writer(io, &buf);
    try out.interface.writeAll("ready\n");
    try out.interface.flush();
    var handler: Handler = .{};
    const dispatcher: Example.Dispatcher(Handler) = .{ .limits = limits, .handler = &handler };
    const sync = dispatcher.dispatch();
    _ = try transport.Server.start(gpa, loop, rt.clock(), .{ .limits = limits }, listener, .fromSync(&sync));
    _ = c.uv_run(loop, c.UV_RUN_DEFAULT);
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--golden")) {
        try golden(init.gpa, init.io);
        return 0;
    }
    if (args.len == 2) {
        try serve(init.gpa, init.io, args[1]);
        return 0;
    }
    var buf: [128]u8 = undefined;
    var err = Io.File.stderr().writer(init.io, &buf);
    err.interface.writeAll("usage: interop_server SOCKET | --golden\n") catch {};
    err.interface.flush() catch {};
    return 2;
}

// PORT STATUS
// source: test/thrift_gen/interop_server.ml
// status: complete
// deviations: serves on the default libuv loop with `Dispatch.fromSync`;
//   usage errors exit 2 instead of raising `Invalid_argument`
