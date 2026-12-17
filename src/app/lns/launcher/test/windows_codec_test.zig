//! Port of test/lns_launcher/windows_codec_test.ml: pure codecs of ADR-0020
//! (notify payloads, notify pipe lines and the socket handoff line).
//! Deterministic: fixed-seed random inputs.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Notify = @import("../notify.zig");
const Handoff = @import("../socket_handoff.zig");
const Notification = @import("../protocol.zig").Notification;

fn notificationToString(a: Allocator, n: Notification) ![]const u8 {
    return switch (n) {
        .ready => "READY",
        .stopping => "STOPPING",
        .status => |s| std.fmt.allocPrint(a, "STATUS(\"{s}\")", .{s}),
    };
}

fn checkParse(payload: []const u8, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parsed = try Notify.parse(a, payload);
    try testing.expectEqual(expected.len, parsed.len);
    for (parsed, expected) |n, e| try testing.expectEqualStrings(e, try notificationToString(a, n));
}

fn feedAll(a: Allocator, lines: *Notify.Lines, chunks: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (chunks) |c| try out.appendSlice(a, try lines.feed(a, c));
    return out.items;
}

fn checkLines(max_line_bytes: i64, chunks: []const []const u8, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var lines = try Notify.Lines.init(testing.allocator, max_line_bytes);
    defer lines.deinit();
    const actual = try feedAll(arena_state.allocator(), &lines, chunks);
    try testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |x, e| try testing.expectEqualStrings(e, x);
}

fn checkHandoffError(expected: Handoff.Error, line: []const u8) !void {
    var out: [Handoff.max_bytes]u8 = undefined;
    switch (Handoff.decode(&out, line)) {
        .err => |actual| try testing.expectEqual(expected, actual),
        .ok => return error.TestUnexpectedResult,
    }
}

test "launcher windows codecs" {
    const gpa = testing.allocator;
    try checkParse("READY=1", &.{"READY"});
    try checkParse("READY=1\nSTATUS=standby\nSTOPPING=1", &.{ "READY", "STATUS(\"standby\")", "STOPPING" });
    try checkParse("STATUS=", &.{"STATUS(\"\")"});
    try checkParse("STATUS=\xff\xfe", &.{});
    try checkParse("READY=0\nWATCHDOG=1\n\nready=1", &.{});
    try checkParse("", &.{});
    // Lines.
    try checkLines(16, &.{ "READ", "Y=1\nSTA", "TUS=active\n", "STOPPING=1" }, &.{ "READY=1", "STATUS=active" });
    try checkLines(4, &.{"\n\nab\n"}, &.{ "", "", "ab" });
    try checkLines(4, &.{"abcd\n"}, &.{"abcd"});
    try checkLines(4, &.{ "abc", "de", "fgh\nok\n" }, &.{"ok"});
    try checkLines(2, &.{"abc\nxy\n"}, &.{"xy"});
    try testing.expectError(error.InvalidArgument, Notify.Lines.init(gpa, 0));

    // Any split of a stream gives the same lines.
    var prng = std.Random.DefaultPrng.init(20);
    const random = prng.random();
    const stream = "READY=1\nSTATUS=standby\nxxxxxxxxxxxxxxxxxxxxxxxxx\nSTOPPING=1\n";
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var whole_lines = try Notify.Lines.init(gpa, 16);
    defer whole_lines.deinit();
    const whole = try whole_lines.feed(arena, stream);
    for (0..200) |_| {
        var lines = try Notify.Lines.init(gpa, 16);
        defer lines.deinit();
        var chunks: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        while (start < stream.len) {
            const length = @min(1 + random.uintLessThan(usize, 8), stream.len - start);
            try chunks.append(arena, stream[start..][0..length]);
            start += length;
        }
        const actual = try feedAll(arena, &lines, chunks.items);
        try testing.expectEqual(whole.len, actual.len);
        for (actual, whole) |x, w| try testing.expectEqualStrings(w, x);
    }

    // Socket handoff.
    var bytes_buf: [Handoff.max_bytes]u8 = undefined;
    var line_buf: [Handoff.max_line_bytes]u8 = undefined;
    var out: [Handoff.max_bytes]u8 = undefined;
    for (0..500) |_| {
        const bytes = bytes_buf[0 .. 1 + random.uintLessThan(usize, Handoff.max_bytes)];
        random.bytes(bytes);
        const line = try Handoff.encode(&line_buf, bytes);
        try testing.expect(line.len <= Handoff.max_line_bytes);
        switch (Handoff.decode(&out, line)) {
            .ok => |decoded| try testing.expectEqualSlices(u8, bytes, decoded),
            .err => |e| {
                std.debug.print("round trip failed: {s}\n", .{e.message()});
                return error.TestUnexpectedResult;
            },
        }
    }
    try testing.expectEqualStrings("tagline-socket-v1 00abff", try Handoff.encode(&line_buf, "\x00\xab\xff"));
    try checkHandoffError(.missing_tag, "");
    try checkHandoffError(.missing_tag, "00abff");
    try checkHandoffError(.missing_tag, "tagline-socket-v2 00");
    try checkHandoffError(.empty, "tagline-socket-v1 ");
    try checkHandoffError(.invalid_hex, "tagline-socket-v1 0");
    try checkHandoffError(.invalid_hex, "tagline-socket-v1 0G");
    try checkHandoffError(.invalid_hex, "tagline-socket-v1 AB");
    try checkHandoffError(.invalid_hex, "tagline-socket-v1 00\n");
    const too_long = "tagline-socket-v1 " ++ @as([2 * Handoff.max_bytes + 2]u8, @splat('0'));
    try checkHandoffError(.too_long, too_long);
    try testing.expectError(error.InvalidArgument, Handoff.encode(&line_buf, ""));
    const big: [Handoff.max_bytes + 1]u8 = @splat('x');
    try testing.expectError(error.InvalidArgument, Handoff.encode(&line_buf, &big));

    // Arbitrary input never fails untyped.
    var prefixed: [18 + 64]u8 = undefined;
    @memcpy(prefixed[0..18], "tagline-socket-v1 ");
    for (0..2000) |_| {
        var round = std.heap.ArenaAllocator.init(gpa);
        defer round.deinit();
        const n = random.uintLessThan(usize, 64);
        const line = prefixed[18..][0..n];
        random.bytes(line);
        _ = Handoff.decode(&out, prefixed[0 .. 18 + n]);
        _ = Handoff.decode(&out, line);
        _ = try Notify.parse(round.allocator(), line);
    }
}
