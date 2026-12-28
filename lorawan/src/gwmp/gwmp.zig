//! Semtech Gateway Messaging Protocol (GWMP, "Semtech UDP"), version 2.
//!
//! Port of lib/lorawan/gwmp.ml. Pure codec between UDP datagram payloads and
//! typed packets: no I/O, never fails on untrusted input except through
//! `Error`, and keeps JSON payloads (`rxpk`/`stat`, `txpk`, TX_ACK
//! `txpk_ack`) as raw bytes.
//!
//! Datagram layout:
//! - byte 0: protocol version `0x02`;
//! - bytes 1–2: random token chosen by the sender of the request;
//! - byte 3: identifier (`0x00` PUSH_DATA, `0x01` PUSH_ACK, `0x02`
//!   PULL_DATA, `0x03` PULL_RESP, `0x04` PULL_ACK, `0x05` TX_ACK);
//! - bytes 4–11: gateway EUI, for PUSH_DATA, PULL_DATA and TX_ACK only;
//! - then the JSON payload for PUSH_DATA, PULL_RESP and TX_ACK.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Result = @import("compat").Result;

/// A gateway EUI-64: exactly 8 bytes in wire (big-endian) order.
pub const GatewayEui = struct {
    bytes: [8]u8,

    pub const length = 8;

    /// Accepts exactly 8 raw bytes, in wire order.
    pub fn ofString(raw: []const u8) ?GatewayEui {
        if (raw.len != length) return null;
        return .{ .bytes = raw[0..length].* };
    }

    /// Accepts exactly 16 hexadecimal digits, upper or lower case, with no
    /// separators or prefix.
    pub fn ofHex(s: []const u8) ?GatewayEui {
        if (s.len != 2 * length) return null;
        var out: GatewayEui = undefined;
        for (&out.bytes, 0..) |*b, i| {
            const hi = std.fmt.charToDigit(s[2 * i], 16) catch return null;
            const lo = std.fmt.charToDigit(s[2 * i + 1], 16) catch return null;
            b.* = hi << 4 | lo;
        }
        return out;
    }

    /// 16 lower-case hexadecimal digits.
    pub fn toHex(self: GatewayEui) [16]u8 {
        return std.fmt.bytesToHex(self.bytes, .lower);
    }

    /// The EUI as an unsigned 64-bit big-endian value.
    pub fn toU64(self: GatewayEui) u64 {
        return std.mem.readInt(u64, &self.bytes, .big);
    }

    pub fn eql(a: GatewayEui, b: GatewayEui) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn order(a: GatewayEui, b: GatewayEui) std.math.Order {
        return std.mem.order(u8, &a.bytes, &b.bytes);
    }
};

/// A 16-bit token. Acknowledgements echo the request's token.
pub const Token = u16;

/// Null outside `0..0xFFFF`.
pub fn tokenOfInt(n: i64) ?Token {
    return std.math.cast(Token, n);
}

/// JSON payloads borrow from the decoded datagram.
pub const Packet = union(enum) {
    /// Gateway → server: uplinks and status (`rxpk`/`stat` JSON).
    push_data: struct { token: Token, gateway: GatewayEui, json: []const u8 },
    /// Server → gateway.
    push_ack: struct { token: Token },
    /// Gateway → server keepalive; opens the downlink path.
    pull_data: struct { token: Token, gateway: GatewayEui },
    /// Server → gateway.
    pull_ack: struct { token: Token },
    /// Server → gateway: downlink (`txpk` JSON).
    pull_resp: struct { token: Token, json: []const u8 },
    /// Gateway → server: downlink result; `json` may be empty.
    tx_ack: struct { token: Token, gateway: GatewayEui, json: []const u8 },

    pub fn token(self: Packet) Token {
        return switch (self) {
            inline else => |p| p.token,
        };
    }

    pub fn eql(a: Packet, b: Packet) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .push_data => |p| p.token == b.push_data.token and p.gateway.eql(b.push_data.gateway) and std.mem.eql(u8, p.json, b.push_data.json),
            .push_ack => |p| p.token == b.push_ack.token,
            .pull_data => |p| p.token == b.pull_data.token and p.gateway.eql(b.pull_data.gateway),
            .pull_ack => |p| p.token == b.pull_ack.token,
            .pull_resp => |p| p.token == b.pull_resp.token and std.mem.eql(u8, p.json, b.pull_resp.json),
            .tx_ack => |p| p.token == b.tx_ack.token and p.gateway.eql(b.tx_ack.gateway) and std.mem.eql(u8, p.json, b.tx_ack.json),
        };
    }
};

/// 65535: the largest UDP payload a datagram can carry (and the default
/// receive buffer). Longer inputs are rejected.
pub const max_datagram_bytes = 65535;

/// 16384 bytes (16 KiB): the largest JSON payload accepted by `decode`.
///
/// The reference Semtech packet forwarder sizes its upstream buffer at about
/// 540 bytes per `rxpk` for up to 8 packets plus a `stat` object (under
/// 5 KiB), and its downlink buffer at 1000 bytes. 16 KiB leaves room for
/// forwarders that batch more packets or add fields, while bounding the
/// input handed to a JSON parser far below `max_datagram_bytes`.
pub const max_json_bytes = 16384;

const version = 0x02;
const header_bytes = 4;
const eui_header_bytes = header_bytes + GatewayEui.length;
const id_push_data = 0x00;
const id_push_ack = 0x01;
const id_pull_data = 0x02;
const id_pull_resp = 0x03;
const id_pull_ack = 0x04;
const id_tx_ack = 0x05;

pub const Error = union(enum) {
    /// Input longer than `max_datagram_bytes`.
    datagram_too_large: struct { length: usize },
    /// Fewer than 4 bytes.
    short_header: struct { length: usize },
    /// Byte 0 is not `0x02`.
    unsupported_version: u8,
    /// Byte 3 is not a known identifier.
    unknown_identifier: u8,
    /// PUSH_DATA, PULL_DATA or TX_ACK shorter than 12 bytes.
    truncated_gateway_eui: struct { length: usize },
    /// Bytes after a packet that carries no payload (PUSH_ACK, PULL_ACK,
    /// PULL_DATA).
    trailing_bytes: struct { identifier: u8, count: usize },
    /// PUSH_DATA or PULL_RESP with an empty JSON payload.
    missing_payload: struct { identifier: u8 },
    /// JSON payload longer than `max_json_bytes`.
    payload_too_large: struct { length: usize },

    pub fn eql(a: Error, b: Error) bool {
        return std.meta.eql(a, b);
    }

    /// `error_to_string`.
    pub fn format(self: Error, w: *Writer) Writer.Error!void {
        switch (self) {
            .datagram_too_large => |e| try w.print("datagram too large: {d} bytes (limit {d})", .{ e.length, max_datagram_bytes }),
            .short_header => |e| try w.print("short header: {d} bytes (need {d})", .{ e.length, header_bytes }),
            .unsupported_version => |v| try w.print("unsupported protocol version 0x{x:0>2}", .{v}),
            .unknown_identifier => |id| try w.print("unknown identifier 0x{x:0>2}", .{id}),
            .truncated_gateway_eui => |e| try w.print("truncated gateway EUI: {d} bytes (need {d})", .{ e.length, eui_header_bytes }),
            .trailing_bytes => |e| try w.print("{d} trailing bytes after packet 0x{x:0>2}", .{ e.count, e.identifier }),
            .missing_payload => |e| try w.print("missing JSON payload for packet 0x{x:0>2}", .{e.identifier}),
            .payload_too_large => |e| try w.print("JSON payload too large: {d} bytes (limit {d})", .{ e.length, max_json_bytes }),
        }
    }
};

/// Decode one datagram payload. The JSON payload is not parsed or
/// validated, only bounded by `max_json_bytes`; it borrows from `s`.
pub fn decode(s: []const u8) Result(Packet, Error) {
    const length = s.len;
    if (length > max_datagram_bytes) return .{ .err = .{ .datagram_too_large = .{ .length = length } } };
    if (length < header_bytes) return .{ .err = .{ .short_header = .{ .length = length } } };
    const v = s[0];
    const token: Token = @as(u16, s[1]) << 8 | s[2];
    const identifier = s[3];
    if (v != version) return .{ .err = .{ .unsupported_version = v } };
    const Helpers = struct {
        fn noPayload(len: usize, id: u8, offset: usize, packet: Packet) Result(Packet, Error) {
            if (len == offset) return .{ .ok = packet };
            return .{ .err = .{ .trailing_bytes = .{ .identifier = id, .count = len - offset } } };
        }
        fn payload(raw: []const u8, id: u8, offset: usize, allow_empty: bool) Result([]const u8, Error) {
            const n = raw.len - offset;
            if (n == 0 and !allow_empty) return .{ .err = .{ .missing_payload = .{ .identifier = id } } };
            if (n > max_json_bytes) return .{ .err = .{ .payload_too_large = .{ .length = n } } };
            return .{ .ok = raw[offset..] };
        }
    };
    switch (identifier) {
        id_push_ack => return Helpers.noPayload(length, identifier, header_bytes, .{ .push_ack = .{ .token = token } }),
        id_pull_ack => return Helpers.noPayload(length, identifier, header_bytes, .{ .pull_ack = .{ .token = token } }),
        id_pull_resp => return switch (Helpers.payload(s, identifier, header_bytes, false)) {
            .ok => |json| .{ .ok = .{ .pull_resp = .{ .token = token, .json = json } } },
            .err => |e| .{ .err = e },
        },
        id_pull_data, id_push_data, id_tx_ack => {
            if (length < eui_header_bytes) return .{ .err = .{ .truncated_gateway_eui = .{ .length = length } } };
            const gateway: GatewayEui = .{ .bytes = s[header_bytes..eui_header_bytes].* };
            if (identifier == id_pull_data) return Helpers.noPayload(length, identifier, eui_header_bytes, .{ .pull_data = .{ .token = token, .gateway = gateway } });
            const json = switch (Helpers.payload(s, identifier, eui_header_bytes, identifier == id_tx_ack)) {
                .ok => |j| j,
                .err => |e| return .{ .err = e },
            };
            return .{ .ok = if (identifier == id_push_data)
                .{ .push_data = .{ .token = token, .gateway = gateway, .json = json } }
            else
                .{ .tx_ack = .{ .token = token, .gateway = gateway, .json = json } } };
        },
        else => return .{ .err = .{ .unknown_identifier = identifier } },
    }
}

/// Writes the encoded packet. `json` is not checked against
/// `max_json_bytes`; callers building PULL_RESP from untrusted data must
/// bound it themselves. For every packet `p` that `decode` accepts,
/// `decode(encode(p)) == p`.
pub fn write(w: *Writer, packet: Packet) Writer.Error!void {
    const identifier: u8, const gateway: ?GatewayEui, const json: []const u8 = switch (packet) {
        .push_data => |p| .{ id_push_data, p.gateway, p.json },
        .push_ack => .{ id_push_ack, null, "" },
        .pull_data => |p| .{ id_pull_data, p.gateway, "" },
        .pull_ack => .{ id_pull_ack, null, "" },
        .pull_resp => |p| .{ id_pull_resp, null, p.json },
        .tx_ack => |p| .{ id_tx_ack, p.gateway, p.json },
    };
    const token = packet.token();
    try w.writeAll(&.{ version, @intCast(token >> 8), @truncate(token), identifier });
    if (gateway) |g| try w.writeAll(&g.bytes);
    try w.writeAll(json);
}

/// Encode a packet into owned bytes.
pub fn encode(gpa: Allocator, packet: Packet) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, packet) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// PORT STATUS
// source: lib/lorawan/gwmp.ml (+ .mli)
// status: complete
// divergences: `Gateway_eui.t` is `[8]u8` (`to_string` → `.bytes`);
//   `Token.t` is `u16` (`Token.of_int` → `tokenOfInt`); decoded JSON
//   borrows from the input; `error_to_string` → `Error.format`; `encode`
//   allocates (or `write` streams).

// Port of test/lorawan/gwmp_test.ml.
const testing = std.testing;
const eui_raw = "\xaa\x55\x5a\x00\x00\x00\x01\x01";
const eui = GatewayEui{ .bytes = eui_raw.* };
const rxpk = "{\"rxpk\":[{\"tmst\":1,\"data\":\"QAE=\"}]}";
const txpk = "{\"txpk\":{\"imme\":true,\"data\":\"YA==\"}}";

const all_packets = [_]Packet{
    .{ .push_data = .{ .token = 0xBEEF, .gateway = eui, .json = rxpk } },
    .{ .push_ack = .{ .token = 0xBEEF } },
    .{ .pull_data = .{ .token = 0xBEEF, .gateway = eui } },
    .{ .pull_ack = .{ .token = 0xBEEF } },
    .{ .pull_resp = .{ .token = 0xBEEF, .json = txpk } },
    .{ .tx_ack = .{ .token = 0xBEEF, .gateway = eui, .json = "{\"txpk_ack\":{}}" } },
    .{ .tx_ack = .{ .token = 0, .gateway = eui, .json = "" } },
};

fn roundTrip(p: Packet) !Packet {
    const bytes = try encode(testing.allocator, p);
    defer testing.allocator.free(bytes);
    const q = decode(bytes).ok;
    try testing.expect(q.eql(p));
    return q;
}

test "gwmp limits" {
    try testing.expectEqual(65535, max_datagram_bytes);
    try testing.expect(max_json_bytes > 0 and max_json_bytes + 12 <= max_datagram_bytes);
}

test "gwmp round trip" {
    for (all_packets) |p| {
        const q = try roundTrip(p);
        try testing.expect(q.token() == 0xBEEF or q.token() == 0);
    }
    // Token boundaries survive the big-endian encoding.
    for ([_]u16{ 0, 1, 0xFF, 0x100, 0xFFFF }) |n| try testing.expectEqual(n, (try roundTrip(.{ .pull_ack = .{ .token = n } })).token());
    // A payload exactly at the limit is accepted.
    const big: [max_json_bytes]u8 = @splat('x');
    _ = try roundTrip(.{ .pull_resp = .{ .token = 1, .json = &big } });
}

fn expectEncode(expected: []const u8, p: Packet) !void {
    const bytes = try encode(testing.allocator, p);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, expected, bytes);
}

fn expectDecode(expected: Packet, raw: []const u8) !void {
    try testing.expect(decode(raw).ok.eql(expected));
}

test "gwmp vectors" {
    const push_data = "\x02\x12\x34\x00" ++ eui_raw ++ rxpk;
    const pd: Packet = .{ .push_data = .{ .token = 0x1234, .gateway = eui, .json = rxpk } };
    try expectEncode(push_data, pd);
    try expectDecode(pd, push_data);
    try expectEncode("\x02\x12\x34\x01", .{ .push_ack = .{ .token = 0x1234 } });
    try expectDecode(.{ .push_ack = .{ .token = 0x1234 } }, "\x02\x12\x34\x01");
    const pull_data = "\x02\x12\x34\x02" ++ eui_raw;
    try expectEncode(pull_data, .{ .pull_data = .{ .token = 0x1234, .gateway = eui } });
    try expectDecode(.{ .pull_data = .{ .token = 0x1234, .gateway = eui } }, pull_data);
    try expectEncode("\x02\x12\x34\x04", .{ .pull_ack = .{ .token = 0x1234 } });
    try expectDecode(.{ .pull_ack = .{ .token = 0x1234 } }, "\x02\x12\x34\x04");
    try expectEncode("\x02\x12\x34\x03" ++ txpk, .{ .pull_resp = .{ .token = 0x1234, .json = txpk } });
    try expectDecode(.{ .tx_ack = .{ .token = 0x1234, .gateway = eui, .json = "" } }, "\x02\x12\x34\x05" ++ eui_raw);
}

fn rejects(input: []const u8, expected: Error) !void {
    const e = decode(input).err;
    if (!e.eql(expected)) {
        std.debug.print("unexpected error {f}, expected {f}\n", .{ e, expected });
        return error.TestUnexpectedResult;
    }
    var buf: [128]u8 = undefined;
    try testing.expect((try std.fmt.bufPrint(&buf, "{f}", .{e})).len > 0);
}

test "gwmp rejections" {
    try rejects("", .{ .short_header = .{ .length = 0 } });
    try rejects("\x02\x12\x34", .{ .short_header = .{ .length = 3 } });
    try rejects("\x01\x12\x34\x01", .{ .unsupported_version = 1 });
    try rejects("\x03\x12\x34\x00" ++ eui_raw ++ rxpk, .{ .unsupported_version = 3 });
    try rejects("\x02\x12\x34\x06", .{ .unknown_identifier = 6 });
    try rejects("\x02\x12\x34\xff", .{ .unknown_identifier = 0xff });
    for ([_]u8{ 0x00, 0x02, 0x05 }) |id| {
        for (0..8) |n| {
            var input: [12]u8 = ("\x02\x12\x34" ++ [_]u8{0} ++ eui_raw).*;
            input[3] = id;
            try rejects(input[0 .. 4 + n], .{ .truncated_gateway_eui = .{ .length = 4 + n } });
        }
    }
    try rejects("\x02\x12\x34\x01\x00", .{ .trailing_bytes = .{ .identifier = 1, .count = 1 } });
    try rejects("\x02\x12\x34\x04abc", .{ .trailing_bytes = .{ .identifier = 4, .count = 3 } });
    try rejects("\x02\x12\x34\x02" ++ eui_raw ++ "{}", .{ .trailing_bytes = .{ .identifier = 2, .count = 2 } });
    try rejects("\x02\x12\x34\x00" ++ eui_raw, .{ .missing_payload = .{ .identifier = 0 } });
    try rejects("\x02\x12\x34\x03", .{ .missing_payload = .{ .identifier = 3 } });
    const over: [max_json_bytes + 1]u8 = @splat('x');
    const too_large: Error = .{ .payload_too_large = .{ .length = max_json_bytes + 1 } };
    try rejects("\x02\x12\x34\x00" ++ eui_raw ++ over, too_large);
    try rejects("\x02\x12\x34\x03" ++ over, too_large);
    try rejects("\x02\x12\x34\x05" ++ eui_raw ++ over, too_large);
    const huge = try testing.allocator.alloc(u8, 4 + max_datagram_bytes);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    @memcpy(huge[0..4], "\x02\x12\x34\x03");
    try rejects(huge, .{ .datagram_too_large = .{ .length = max_datagram_bytes + 4 } });
}

// The codec must never fail unexpectedly: decode every short prefix and a
// deterministic pseudo-random corpus; decoded packets re-encode exactly.
test "gwmp never raises" {
    for (all_packets) |p| {
        const s = try encode(testing.allocator, p);
        defer testing.allocator.free(s);
        for (0..s.len + 1) |n| _ = decode(s[0..n]);
    }
    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    var buf: [41]u8 = undefined;
    for (0..5000) |_| {
        const n = r.uintLessThan(usize, 40);
        r.bytes(buf[0..n]);
        var s: []const u8 = buf[0..n];
        if (n > 0 and r.boolean()) {
            std.mem.copyBackwards(u8, buf[1 .. n + 1], buf[0..n]);
            buf[0] = 0x02;
            s = buf[0 .. n + 1];
        }
        switch (decode(s)) {
            .ok => |p| {
                const e = try encode(testing.allocator, p);
                defer testing.allocator.free(e);
                try testing.expectEqualSlices(u8, s, e);
            },
            .err => {},
        }
    }
}

test "gwmp eui" {
    for ([_][]const u8{ "aa555a0000000101", "AA555A0000000101", "aA555a0000000101" }) |h|
        try testing.expectEqualSlices(u8, eui_raw, &GatewayEui.ofHex(h).?.bytes);
    try testing.expectEqualStrings("aa555a0000000101", &eui.toHex());
    try testing.expectEqualStrings("0000000000000000", &GatewayEui.ofString(&@as([8]u8, @splat(0))).?.toHex());
    try testing.expectEqualStrings("ffffffffffffffff", &GatewayEui.ofString(&@as([8]u8, @splat(0xff))).?.toHex());
    try testing.expectEqualStrings("0123456789abcdef", &GatewayEui.ofHex("0123456789ABCDEF").?.toHex());
    for ([_][]const u8{ "", "aa555a000000010", "aa555a00000001011", "aa555a000000010g", "aa:55:5a:00:00:00:01:01", "0xaa555a00000001", " aa555a000000010" }) |s|
        try testing.expect(GatewayEui.ofHex(s) == null);
    try testing.expect(GatewayEui.ofString("1234567") == null);
    try testing.expect(GatewayEui.ofString("123456789") == null);
    try testing.expect(eui.eql(GatewayEui.ofHex("AA555A0000000101").?));
    try testing.expect(eui.order(GatewayEui.ofHex("ab00000000000000").?) == .lt);
    try testing.expect(tokenOfInt(-1) == null and tokenOfInt(0x10000) == null and tokenOfInt(0xFFFF).? == 0xFFFF);
}

// PORT STATUS
// source: test/lorawan/gwmp_test.ml
// status: complete
// divergences: the random corpus uses `std.Random.DefaultPrng` seeded 42
//   (not OCaml's `Random.State`), so the corpus differs; the property is
//   the same.
