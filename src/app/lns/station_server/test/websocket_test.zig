//! The Station framing and upgrade parser against bytes produced by the
//! pinned OCaml libraries (ocaml-websocket `write_frame_to_buf ~mode:Server`,
//! `Frame.close`, `b64_encoded_sha1sum`, and Cohttp's `Response.write_header`
//! as `upgrade`/`http_reject` call it), and the request parser's quirks.

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const Server = @import("../../station_server.zig");
const Ws = Server.WebSocket;
const Http = Server.UpgradeRequest;

test "websocket server frames match ocaml-websocket" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try Ws.appendFrame(&out, gpa, .close, &Ws.closePayload(1000));
    try testing.expectEqualSlices(u8, "\x88\x02\x03\xe8", out.items);
    out.clearRetainingCapacity();
    try Ws.appendFrame(&out, gpa, .close, "");
    try testing.expectEqualSlices(u8, "\x88\x00", out.items);
    out.clearRetainingCapacity();
    const a200: [200]u8 = @splat('a');
    try Ws.appendFrame(&out, gpa, .text, &a200);
    try testing.expectEqualSlices(u8, "\x81\x7e\x00\xc8", out.items[0..4]);
    try testing.expectEqualSlices(u8, &a200, out.items[4..]);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &Ws.acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "websocket client frames parse incrementally" {
    var frame = [_]u8{ 0x81, 0x83, 1, 2, 3, 4, 'a' ^ 1, 'b' ^ 2, 'c' ^ 3, 0x89 };
    for (0..9) |n| try testing.expect(Ws.parse(frame[0..n], false, 32) == .partial);
    switch (Ws.parse(&frame, false, 32)) {
        .frame => |f| {
            try testing.expectEqual(Ws.Opcode.text, f.frame.opcode);
            try testing.expectEqualStrings("abc", f.frame.content);
            try testing.expectEqual(@as(usize, 9), f.consumed);
        },
        else => return error.TestUnexpectedResult,
    }
    var short = [_]u8{ 0x81, 0x83, 1, 2 };
    switch (Ws.parse(&short, true, 32)) {
        .failed => |failure| try testing.expectEqual(@as(?u16, null), failure.closeCode()),
        else => return error.TestUnexpectedResult,
    }
    var one = [_]u8{0x81};
    try testing.expect(Ws.parse(&one, true, 32) == .eof);
    var close1 = [_]u8{ 0x88, 0x81 };
    try testing.expect(Ws.parse(&close1, false, 32).failed == .close_frame_with_one_byte_payload);
    var ping = [_]u8{ 0x09, 0x80 };
    try testing.expect(Ws.parse(&ping, false, 32).failed == .fragmented_control_frame);
    var big_ping = [_]u8{ 0x89, 0xfe };
    try testing.expect(Ws.parse(&big_ping, false, 32).failed == .control_frame_too_big);
    var reserved = [_]u8{ 0x83, 0x80 };
    var text: [32]u8 = undefined;
    try testing.expectEqualStrings("reserved opcode 3", try std.fmt.bufPrint(&text, "{f}", .{Ws.parse(&reserved, false, 32).failed}));
}

test "websocket valid close payloads" {
    try testing.expect(Ws.validClose(""));
    try testing.expect(!Ws.validClose("\x03"));
    try testing.expect(Ws.validClose("\x03\xe8ok"));
    try testing.expect(!Ws.validClose("\x03\xedx")); // 1005
    try testing.expect(Ws.validClose("\x0b\xb8")); // 3000
    try testing.expect(!Ws.validClose("\x03\xe8\xff"));
}

test "upgrade request parsing follows the http parser" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = (try Http.parse(a, "GET /x HTTP/1.1\r\nHost:   h  \r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\n\r\nrest")).ok;
    try testing.expectEqualStrings("GET", ok.request.meth);
    try testing.expectEqualStrings("/x", ok.request.resource);
    try testing.expectEqualStrings("h", ok.request.single("HOST").?);
    try testing.expect(ok.request.upgradePresent());
    try testing.expectEqual(@as(usize, "GET /x HTTP/1.1\r\nHost:   h  \r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\n\r\n".len), ok.consumed);
    try testing.expect(try Http.parse(a, "GET /x HTTP/1.1\r\nHost: h\r\n") == .partial);
    try testing.expect(try Http.parse(a, "GET /x HTTP/2.0\r\n\r\n") == .invalid);
    try testing.expect(try Http.parse(a, "GET /x HTTP/1.1\r\nBad Key: v\r\n\r\n") == .invalid);
    try testing.expect(try Http.parse(a, "GET /x HTTP/1.1\r\n: v\r\n\r\n") == .invalid);
    try testing.expect(try Http.parse(a, "GET x HTTP/1.1\r\n\r\n") == .invalid);
    try testing.expect((try Http.parse(a, "GET http://h/x HTTP/1.1\r\n\r\n")) == .ok);
    const twice = (try Http.parse(a, "GET / HTTP/1.1\r\nA: 1\r\na: 2\r\n\r\n")).ok.request;
    try testing.expectEqual(@as(usize, 2), twice.count("a"));
    try testing.expectEqual(@as(?[]const u8, null), twice.single("a"));
    try testing.expect(Http.validKey("dGhlIHNhbXBsZSBub25jZQ=="));
    try testing.expect(!Http.validKey("dGhlIHNhbXBsZSBub25jZQ="));
    try testing.expect(!Http.validKey("dGhlIHNhbXBsZSBub25jZ*=="));
}
