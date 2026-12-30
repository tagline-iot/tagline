//! A Thrift server and client over TCP, with the blocking sockets of
//! `std.Io`. The server answers one connection in another task.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const wire = @import("thrift").wire;
const calculator = @import("calculator_idl").Define(wire, .{});
const Calculator = calculator.Calculator;

const limits = wire.default_limits;

/// The service. Each method returns its result or a declared exception.
const Handler = struct {
    pub fn ping(_: *Handler, _: Allocator, _: Calculator.ping_args) !wire.Result(void, Calculator.ping_exception) {
        return .{ .ok = {} };
    }

    pub fn calculate(_: *Handler, _: Allocator, args: Calculator.calculate_args) !wire.Result(i32, Calculator.calculate_exception) {
        const work = args.work;
        switch (work.operation) {
            .Add => return .{ .ok = work.left +% work.right },
            .Divide => {
                if (work.right == 0) return .{ .err = .{ .invalid = .{ .message = "division by zero" } } };
                return .{ .ok = std.math.divTrunc(i32, work.left, work.right) catch
                    return .{ .err = .{ .invalid = .{ .message = "overflow" } } } };
            },
            // Enums are open: a newer client may send a number unknown here.
            _ => return .{ .err = .{ .invalid = .{ .message = "unknown operation" } } },
        }
    }
};

/// Framing over one connection: a 4-byte big-endian length, then the message.
const Connection = struct {
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,

    fn receive(self: *Connection, arena: Allocator) ![]const u8 {
        const raw = try self.reader.interface.takeInt(i32, .big);
        // Check the length before allocating: it comes from the peer.
        const length = switch (wire.Frame.checkLength(limits, raw)) {
            .ok => |n| n,
            .err => return error.InvalidFrame,
        };
        return self.reader.interface.readAlloc(arena, length);
    }

    fn send(self: *Connection, arena: Allocator, message: []const u8) !void {
        const frame = switch (try wire.Frame.encode(arena, limits, message)) {
            .ok => |bytes| bytes,
            .err => return error.MessageTooLarge,
        };
        try self.writer.interface.writeAll(frame);
        try self.writer.interface.flush();
    }

    /// What generated clients need from a transport: send a request, return
    /// the reply. The error type is up to the transport.
    pub fn call(self: *Connection, arena: Allocator, request: []const u8) Allocator.Error!wire.Result([]const u8, anyerror) {
        self.send(arena, request) catch |err| return .{ .err = err };
        const reply = self.receive(arena) catch |err| return .{ .err = err };
        return .{ .ok = reply };
    }
};

fn serve(io: Io, gpa: Allocator, server: *Io.net.Server) !void {
    var stream = try server.accept(io);
    defer stream.close(io);
    var in: [4096]u8 = undefined;
    var out: [4096]u8 = undefined;
    var connection: Connection = .{ .reader = stream.reader(io, &in), .writer = stream.writer(io, &out) };

    var handler: Handler = .{};
    const dispatcher: Calculator.Dispatcher(Handler) = .{ .limits = limits, .handler = &handler };
    const dispatch = dispatcher.dispatch();

    // One arena per request: decoded arguments and the reply live in it.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    while (true) : (_ = arena_state.reset(.retain_capacity)) {
        const request = connection.receive(arena) catch |err| switch (err) {
            error.EndOfStream => return, // the client is done
            else => return err,
        };
        const name = switch (wire.Rpc.envelope(limits, request)) {
            .ok => |envelope| envelope.header.name,
            .err => "", // `run` answers it with a protocol error
        };
        const reply = dispatch.run(arena, name, request) catch
            try wire.Rpc.errorReply(arena, limits, request, .internal_error);
        try connection.send(arena, reply);
        if (wire.Rpc.closesConnection(limits, reply)) return;
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const address: Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serve, .{ io, init.gpa, &server });
    // Stops the server on an early return, whose error is the one to
    // report; after `await` below it gives back the same result again.
    defer serving.cancel(io) catch {};

    {
        var stream = try server.socket.address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var in: [4096]u8 = undefined;
        var out: [4096]u8 = undefined;
        var connection: Connection = .{ .reader = stream.reader(io, &in), .writer = stream.writer(io, &out) };

        const Client = Calculator.Client;
        for ([_]calculator.Work{
            .{ .left = 7, .right = 5, .operation = .Add },
            .{ .left = 7, .right = 0, .operation = .Divide, .note = "fails" },
        }, 1..) |work, seqid| {
            // `false`: the plain method name, without a service prefix.
            const result = try Client.calculate(anyerror, arena, limits, &connection, false, @intCast(seqid), .{ .work = work });
            switch (result) {
                .ok => |value| std.debug.print("{t}({d}, {d}) = {d}\n", .{ work.operation, work.left, work.right, value }),
                .err => |failure| switch (failure) {
                    .declared => |exception| std.debug.print("{t}({d}, {d}): {s}\n", .{ work.operation, work.left, work.right, exception.invalid.message }),
                    else => return error.CallFailed,
                },
            }
        }
    }
    try serving.await(io);
}
