//! Port of test/lns_launcher/protocol_test.ml.

const std = @import("std");
const testing = std.testing;
const Protocol = @import("../protocol.zig");
const Command = Protocol.Command;
const Event = Protocol.Event;
const Error = Protocol.Error;


fn checkRoundtrip(comptime T: type, encode: anytype, decode: anytype, value: T) !void {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const line = try encode(gpa, value);
    defer gpa.free(line);
    switch (try decode(arena_state.allocator(), line)) {
        .ok => |decoded| {
            const again = try encode(gpa, decoded);
            defer gpa.free(again);
            if (std.mem.eql(u8, line, again)) return;
        },
        .err => {},
    }
    std.debug.print("round trip failed: {s}\n", .{line});
    return error.TestUnexpectedResult;
}

fn roundtripCommand(c: Command) !void {
    return checkRoundtrip(Command, Protocol.encodeCommand, Protocol.decodeCommand, c);
}

fn roundtripEvent(e: Event) !void {
    return checkRoundtrip(Event, Protocol.encodeEvent, Protocol.decodeEvent, e);
}

fn checkError(decode: anytype, expected: Error, line: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try decode(arena_state.allocator(), line)) {
        .err => |actual| if (actual != expected) {
            std.debug.print("expected {s}, got {s}\n", .{ expected.message(), actual.message() });
            return error.TestUnexpectedResult;
        },
        .ok => {
            std.debug.print("accepted invalid line: {s}\n", .{line[0..@min(200, line.len)]});
            return error.TestUnexpectedResult;
        },
    }
}

const spec: Protocol.Spawn = .{
    .id = "blue",
    .program = "cli",
    .argv = &.{ "lns", "serve", "" },
    .env = &.{ .{ .name = "MODE", .value = "test" }, .{ .name = "EMPTY", .value = "" } },
    .socket = true,
};

fn withSpawn(s: Protocol.Spawn) Command {
    return .{ .spawn = s };
}

test "launcher protocol" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]Command{ .{ .spawn = spec }, .{ .signal = .{ .id = "blue", .signal = .term } }, .{ .signal = .{ .id = "blue", .signal = .kill } }, .shutdown }) |c| try roundtripCommand(c);
    for ([_]Event{
        .{ .listening = "[::1]:1700" },
        .{ .spawned = .{ .id = "blue", .pid = 42 } },
        .{ .notify = .{ .id = "blue", .notification = .ready } },
        .{ .notify = .{ .id = "green", .notification = .{ .status = "standby" } } },
        .{ .notify = .{ .id = "blue", .notification = .stopping } },
        .{ .exited = .{ .id = "blue", .outcome = .{ .code = 0 } } },
        .{ .exited = .{ .id = "green", .outcome = .{ .signaled = 9 } } },
        .{ .error_event = .{ .id = "blue", .message = "bad program" } },
        .{ .error_event = .{ .id = null, .message = "invalid command" } },
    }) |e| try roundtripEvent(e);

    var s1 = spec;
    s1.argv = &.{"\x00"};
    var s2 = spec;
    s2.env = &.{.{ .name = "A=B", .value = "no" }};
    var s3 = spec;
    s3.env = &.{ .{ .name = "A", .value = "1" }, .{ .name = "A", .value = "2" } };
    const deep = try std.mem.concat(arena, u8, &.{ &@as([30000]u8, @splat('[')), "0", &@as([30000]u8, @splat(']')) });
    for ([_][]const u8{
        "",
        "[]",
        "{\"type\":\"shutdown\"",
        "{\"type\":\"shutdown\"} {}",
        "{\"type\":\"shutdown\",\"type\":\"shutdown\"}",
        "/* comment */ {\"type\":\"shutdown\"}",
        "{type:\"shutdown\"}",
        "{\"type\":\"shutdown\",}",
        "{\"type\":\"shutdown\"}\n",
        "{\"type\":\"signal\",\"id\":\"blue\",\"signal\":\"INT\"}",
        "{\"type\":\"spawn\",\"id\":\"blue\",\"socket\":true}",
        try Protocol.encodeCommand(arena, withSpawn(s1)),
        try Protocol.encodeCommand(arena, withSpawn(s2)),
        try Protocol.encodeCommand(arena, withSpawn(s3)),
        deep,
    }) |line| try checkError(Protocol.decodeCommand, .malformed, line);
    for ([_][]const u8{
        "null",
        "{\"type\":\"exited\",\"id\":\"blue\",\"code\":0,\"signal\":9}",
        try Protocol.encodeEvent(arena, .{ .spawned = .{ .id = "blue", .pid = 0 } }),
        try Protocol.encodeEvent(arena, .{ .exited = .{ .id = "blue", .outcome = .{ .signaled = 0 } } }),
    }) |line| try checkError(Protocol.decodeEvent, .malformed, line);

    var numbers: [Protocol.max_arguments + 1][]const u8 = undefined;
    for (&numbers, 0..) |*n, i| n.* = try std.fmt.allocPrint(arena, "{d}", .{i});
    var full = spec;
    full.argv = numbers[0..Protocol.max_arguments];
    try roundtripCommand(withSpawn(full));
    var over = spec;
    over.argv = &numbers;
    try checkError(Protocol.decodeCommand, .too_many_arguments, try Protocol.encodeCommand(arena, withSpawn(over)));

    const shutdown = try Protocol.encodeCommand(arena, .shutdown);
    const exact = try arena.alloc(u8, Protocol.max_line_bytes);
    @memcpy(exact[0..shutdown.len], shutdown);
    @memset(exact[shutdown.len..], ' ');
    switch (try Protocol.decodeCommand(arena, exact)) {
        .ok => |c| try testing.expect(c == .shutdown),
        .err => return error.TestUnexpectedResult, // 64 KiB line rejected
    }
    const longer = try std.mem.concat(arena, u8, &.{ exact, " " });
    try checkError(Protocol.decodeCommand, .line_too_long, longer);
    try checkError(Protocol.decodeEvent, .line_too_long, longer);

    // Fixed-seed fuzz (OCaml Random.State.make [|1700; 10|]; PORTING.md §10).
    var prng = std.Random.DefaultPrng.init(1700_10);
    const random = prng.random();
    const alphabet = "aZ \t\r\n\\\"=\x7f";
    var i: usize = 1;
    while (i <= 1000) : (i += 1) {
        var round = std.heap.ArenaAllocator.init(gpa);
        defer round.deinit();
        const ra = round.allocator();
        const sample = struct {
            fn f(a: std.mem.Allocator, r: std.Random) ![]const u8 {
                const s = try a.alloc(u8, r.uintLessThan(usize, 96));
                for (s) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
                return s;
            }
        }.f;
        const id = try sample(ra, random);
        const argv = try ra.alloc([]const u8, random.uintLessThan(usize, Protocol.max_arguments + 1));
        for (argv) |*a| a.* = try sample(ra, random);
        var s = spec;
        s.id = id;
        s.argv = argv;
        s.env = &.{.{ .name = "VALUE", .value = try sample(ra, random) }};
        s.socket = random.boolean();
        try roundtripCommand(withSpawn(s));
        try roundtripEvent(.{ .notify = .{ .id = id, .notification = .{ .status = try sample(ra, random) } } });
        // Arbitrary input must always return a typed result.
        const bytes = try ra.alloc(u8, random.uintLessThan(usize, 129));
        random.bytes(bytes);
        _ = try Protocol.decodeCommand(ra, bytes);
        _ = try Protocol.decodeEvent(ra, bytes);
        if (i % 100 == 0) try roundtripEvent(.{ .exited = .{ .id = id, .outcome = .{ .code = @intCast(i % 256) } } });
    }
}
