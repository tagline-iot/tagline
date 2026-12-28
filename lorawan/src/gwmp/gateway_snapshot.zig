//! Versioned snapshot of the GWMP gateway table (ADR-0003, decision 5).
//!
//! Port of lib/lorawan/gateway_snapshot.ml. A draining process writes the
//! entries of `Session.exportEntries`; its successor decodes them and passes
//! them to `Session.restore`. The codec does no I/O. `decode` treats its
//! input as untrusted: it is bounded and returns a typed error.
//!
//! Encoding: ASCII text, one record per line, every line ending in `"\n"`,
//! fields separated by one space:
//!
//! ```
//! lorawan-gateway-snapshot 1
//! boot_id 0d6a1a3c-4bd3-4a5e-9f0e-1c2d3e4f5a6b
//! gateway aa555a0000000101 7f000001 40000 1234567890123
//! gateway aa555a0000000202 00000000000000000000000000000001 1700 1234567890999
//! end 2
//! ```
//!
//! - line 1: the magic word and the format version (`version`);
//! - line 2: `boot_id` and the writer's boot ID
//!   (`/proc/sys/kernel/random/boot_id`): 1 to 64 characters out of
//!   `[0-9A-Za-z-]`;
//! - one `gateway` line per entry: the EUI as 16 lower-case hex digits, the
//!   IP as 8 (IPv4) or 32 (IPv6) lower-case hex digits in network order,
//!   the port in decimal (`1..65535`) and the time of the latest PULL_DATA
//!   in decimal nanoseconds of the monotonic clock (`0..maxInt(i64)`);
//! - a final `end N` line, where `N` is the number of `gateway` lines, so a
//!   truncated file is detected.
//!
//! Decimal numbers are plain digits. Hex digits may be upper or lower case
//! on input. The file holds gateway addresses and ports only, never
//! payloads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Result = @import("compat").Result;
const fmt = @import("compat").fmt;
const Gwmp = @import("gwmp.zig");
const Session = @import("udp_session.zig");
const GatewayEui = Gwmp.GatewayEui;

pub const version = 1;
const magic = "lorawan-gateway-snapshot";

/// 1 MiB: the largest input `decode` reads. A `gateway` line is at most 89
/// bytes, so `max_entries` entries fit with room to spare.
pub const max_snapshot_bytes = 1_048_576;

/// The most `gateway` lines accepted. The default gateway table bound is
/// 4096.
pub const max_entries = 10_000;

/// EUI, latest PULL_DATA source address and its monotonic timestamp in
/// nanoseconds, as `Session.exportEntries` returns them.
pub const Entry = Session.ExportEntry;

/// `boot_id` borrows from the decoded input; `entries` is owned.
pub const Snapshot = struct {
    boot_id: []const u8,
    entries: []Entry,

    pub fn deinit(self: Snapshot, gpa: Allocator) void {
        gpa.free(self.entries);
    }
};

pub const Error = union(enum) {
    /// Input over `max_snapshot_bytes`.
    too_large: struct { length: usize },
    /// The first line is not `lorawan-gateway-snapshot N`.
    not_a_snapshot,
    /// The magic word is right but the version is not `version`.
    unknown_version: []const u8,
    /// No `boot_id` line, or an empty or malformed boot ID.
    missing_boot_id,
    /// A line that is not a `gateway` or `end` record, or has the wrong
    /// number of fields. Lines are numbered from 1.
    malformed_line: struct { line: usize },
    bad_eui: struct { line: usize },
    bad_ip: struct { line: usize },
    bad_port: struct { line: usize },
    /// Not a decimal number, or above `maxInt(i64)`.
    bad_time: struct { line: usize },
    negative_time: struct { line: usize },
    duplicate_eui: struct { line: usize, eui: [16]u8 },
    too_many_entries: struct { max: usize },
    /// No `end` line, a count that differs from the `gateway` lines, or data
    /// after it.
    truncated,

    pub fn eql(a: Error, b: Error) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .unknown_version => |v| std.mem.eql(u8, v, b.unknown_version),
            else => std.meta.eql(a, b),
        };
    }

    /// `error_to_string`.
    pub fn format(self: Error, w: *Writer) Writer.Error!void {
        switch (self) {
            .too_large => |e| try w.print("snapshot of {d} bytes exceeds {d}", .{ e.length, max_snapshot_bytes }),
            .not_a_snapshot => try w.writeAll("not a gateway snapshot"),
            .unknown_version => |v| {
                try w.writeAll("unknown snapshot version ");
                try fmt.writeEscapedString(w, v);
            },
            .missing_boot_id => try w.writeAll("missing or malformed boot_id"),
            .malformed_line => |e| try w.print("line {d}: malformed", .{e.line}),
            .bad_eui => |e| try w.print("line {d}: invalid gateway EUI", .{e.line}),
            .bad_ip => |e| try w.print("line {d}: invalid IP address", .{e.line}),
            .bad_port => |e| try w.print("line {d}: invalid port", .{e.line}),
            .bad_time => |e| try w.print("line {d}: invalid time", .{e.line}),
            .negative_time => |e| try w.print("line {d}: negative time", .{e.line}),
            .duplicate_eui => |e| try w.print("line {d}: duplicate gateway {s}", .{ e.line, &e.eui }),
            .too_many_entries => |e| try w.print("more than {d} gateways", .{e.max}),
            .truncated => try w.writeAll("snapshot is truncated"),
        }
    }
};

fn validBootId(s: []const u8) bool {
    if (s.len < 1 or s.len > 64) return false;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '-' => {},
        else => return false,
    };
    return true;
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// Decimal digits into a non-negative i64, or null on overflow.
fn i64OfDigits(s: []const u8) ?i64 {
    if (!allDigits(s) or s.len > 19) return null;
    var v: i64 = 0;
    for (s) |c| {
        const d: i64 = c - '0';
        if (v > @divTrunc(std.math.maxInt(i64) - d, 10)) return null;
        v = v * 10 + d;
    }
    return v;
}

/// Renders a snapshot. A `boot_id` that is empty or not in the format above
/// is written as an empty boot ID, which `decode` rejects with
/// `missing_boot_id`, so such a snapshot is never restored. Callers keep
/// `entries` within `max_entries` and free of duplicate EUIs
/// (`Session.exportEntries` does); otherwise `decode` rejects the result.
/// Negative timestamps are likewise rejected on decode.
pub fn write(w: *Writer, boot_id: []const u8, entries: []const Entry) Writer.Error!void {
    try w.print("{s} {d}\n", .{ magic, version });
    try w.print("boot_id {s}\n", .{if (validBootId(boot_id)) boot_id else ""});
    for (entries) |e| {
        try w.print("gateway {s} ", .{&e.gateway.toHex()});
        for (e.address.ip()) |b| try w.print("{x:0>2}", .{b});
        try w.print(" {d} {d}\n", .{ e.address.port, e.last_pull });
    }
    try w.print("end {d}\n", .{entries.len});
}

/// `encode` into owned bytes.
pub fn encode(gpa: Allocator, boot_id: []const u8, entries: []const Entry) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, boot_id, entries) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `s` split on single spaces: the first `max` fields, and whether there
/// were more (which no record accepts).
const Fields = struct { items: []const []const u8, overflow: bool };

fn fields(s: []const u8, comptime max: usize, out: *[max][]const u8) Fields {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, ' ');
    while (it.next()) |f| {
        if (n == max) return .{ .items = out[0..n], .overflow = true };
        out[n] = f;
        n += 1;
    }
    return .{ .items = out[0..n], .overflow = false };
}

fn parseGateway(line: usize, f: []const []const u8) Result(Entry, Error) {
    if (f.len != 4) return .{ .err = .{ .malformed_line = .{ .line = line } } };
    const gateway = GatewayEui.ofHex(f[0]) orelse return .{ .err = .{ .bad_eui = .{ .line = line } } };
    var ip: [16]u8 = undefined;
    const ip_hex = f[1];
    if (ip_hex.len != 8 and ip_hex.len != 32) return .{ .err = .{ .bad_ip = .{ .line = line } } };
    const raw = std.fmt.hexToBytes(&ip, ip_hex) catch return .{ .err = .{ .bad_ip = .{ .line = line } } };
    const port_text = f[2];
    if (!allDigits(port_text) or port_text.len > 5) return .{ .err = .{ .bad_port = .{ .line = line } } };
    const port = std.fmt.parseInt(i64, port_text, 10) catch unreachable;
    if (port < 1 or port > 0xFFFF) return .{ .err = .{ .bad_port = .{ .line = line } } };
    const time_text = f[3];
    const time: i64 = if (time_text.len > 1 and time_text[0] == '-')
        return .{ .err = if (allDigits(time_text[1..])) .{ .negative_time = .{ .line = line } } else .{ .bad_time = .{ .line = line } } }
    else
        i64OfDigits(time_text) orelse return .{ .err = .{ .bad_time = .{ .line = line } } };
    const address = Session.Address.v(raw, port) orelse return .{ .err = .{ .bad_ip = .{ .line = line } } };
    return .{ .ok = .{ .gateway = gateway, .address = address, .last_pull = time } };
}

/// Parses a snapshot. For every `boot_id` and `entries` that `write`
/// accepts, `decode(encode(boot_id, entries))` gives them back.
pub fn decode(gpa: Allocator, s: []const u8) Allocator.Error!Result(Snapshot, Error) {
    if (s.len > max_snapshot_bytes) return .{ .err = .{ .too_large = .{ .length = s.len } } };
    // Every line ends in "\n", so the last split element must be empty.
    var lines = std.mem.splitScalar(u8, s, '\n');
    var buf: [5][]const u8 = undefined;
    const hf = fields(lines.first(), 2, buf[0..2]);
    const header = hf.items;
    if (hf.overflow or header.len != 2 or !std.mem.eql(u8, header[0], magic)) return .{ .err = .not_a_snapshot };
    if (!std.mem.eql(u8, header[1], std.fmt.comptimePrint("{d}", .{version}))) return .{ .err = .{ .unknown_version = header[1] } };
    const boot_line = lines.next() orelse return .{ .err = .missing_boot_id };
    const bf = fields(boot_line, 2, buf[0..2]);
    const boot = bf.items;
    if (bf.overflow or boot.len != 2 or !std.mem.eql(u8, boot[0], "boot_id") or !validBootId(boot[1])) return .{ .err = .missing_boot_id };
    const boot_id = boot[1];

    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);
    var seen: std.AutoHashMapUnmanaged(GatewayEui, void) = .empty;
    defer seen.deinit(gpa);
    var line: usize = 3;
    while (lines.next()) |l| : (line += 1) {
        if (lines.peek() == null and l.len == 0) break; // the final [""]
        const lf = fields(l, 5, &buf);
        const f = lf.items;
        if (std.mem.eql(u8, f[0], "gateway")) {
            if (entries.items.len >= max_entries) return fail(&entries, gpa, .{ .too_many_entries = .{ .max = max_entries } });
            if (lf.overflow) return fail(&entries, gpa, .{ .malformed_line = .{ .line = line } });
            const entry = switch (parseGateway(line, f[1..])) {
                .ok => |e| e,
                .err => |e| return fail(&entries, gpa, e),
            };
            const gop = try seen.getOrPut(gpa, entry.gateway);
            if (gop.found_existing) return fail(&entries, gpa, .{ .duplicate_eui = .{ .line = line, .eui = entry.gateway.toHex() } });
            try entries.append(gpa, entry);
        } else if (!lf.overflow and f.len == 2 and std.mem.eql(u8, f[0], "end")) {
            const n = f[1];
            const rest_is_final = if (lines.next()) |next| next.len == 0 and lines.peek() == null else false;
            if (allDigits(n) and n.len <= 6 and (std.fmt.parseInt(usize, n, 10) catch unreachable) == entries.items.len and rest_is_final)
                return .{ .ok = .{ .boot_id = boot_id, .entries = try entries.toOwnedSlice(gpa) } };
            return fail(&entries, gpa, .truncated);
        } else return fail(&entries, gpa, .{ .malformed_line = .{ .line = line } });
    }
    return fail(&entries, gpa, .truncated);
}

fn fail(entries: *std.ArrayList(Entry), gpa: Allocator, e: Error) Allocator.Error!Result(Snapshot, Error) {
    entries.deinit(gpa);
    entries.* = .empty;
    return .{ .err = e };
}

// PORT STATUS
// source: lib/lorawan/gateway_snapshot.ml (+ .mli)
// status: complete
// divergences: `decode` takes an allocator for the entry list (`boot_id`
//   borrows from the input); `encode` also streams via `write`;
//   `Duplicate_eui.eui` is a `[16]u8` hex string; `error_to_string` →
//   `Error.format`.

// Port of test/lorawan/gateway_snapshot_test.ml.
const testing = std.testing;
const Address = @import("udp_session.zig").Address;
const v4 = Address.v("\x7f\x00\x00\x01", 40000).?;
const v6 = Address.v(&(@as([15]u8, @splat(0)) ++ [_]u8{1}), 1700).?;
const sample_boot_id = "0d6a1a3c-4bd3-4a5e-9f0e-1c2d3e4f5a6b";
const sample_header = "lorawan-gateway-snapshot 1\nboot_id " ++ sample_boot_id ++ "\n";
const gw_line = "gateway aa555a0000000101 7f000001 40000 42\n";

fn gatewayEui(hex: []const u8) Gwmp.GatewayEui {
    return Gwmp.GatewayEui.ofHex(hex).?;
}

fn snapshotEntry(hex: []const u8, a: Address, t: i64) Entry {
    return .{ .gateway = gatewayEui(hex), .address = a, .last_pull = t };
}

const sample_entries = [_]Entry{
    snapshotEntry("aa555a0000000101", v4, 1234567890123),
    snapshotEntry("aa555a0000000202", v6, 0),
    snapshotEntry("ffffffffffffffff", v4, std.math.maxInt(i64)),
};

fn decodesTo(s: []const u8, expected: []const Entry) !void {
    const snap = (try decode(testing.allocator, s)).ok;
    defer snap.deinit(testing.allocator);
    try testing.expectEqualStrings(sample_boot_id, snap.boot_id);
    try testing.expectEqual(expected.len, snap.entries.len);
    for (expected, snap.entries) |e, g| try testing.expect(e.gateway.eql(g.gateway) and e.address.eql(g.address) and e.last_pull == g.last_pull);
}

fn decodeErr(s: []const u8) !Error {
    return switch (try decode(testing.allocator, s)) {
        .ok => |snap| {
            snap.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        },
        .err => |e| e,
    };
}

fn expectErr(expected: Error, s: []const u8) !void {
    const e = try decodeErr(s);
    if (!e.eql(expected)) {
        std.debug.print("got {f}, expected {f}\n", .{ e, expected });
        return error.TestUnexpectedResult;
    }
}

test "gateway snapshot round trip" {
    const gpa = testing.allocator;
    const s = try encode(gpa, sample_boot_id, &sample_entries);
    defer gpa.free(s);
    try decodesTo(s, &sample_entries);
    const empty = try encode(gpa, sample_boot_id, &.{});
    defer gpa.free(empty);
    try decodesTo(empty, &.{});
    const one = try encode(gpa, sample_boot_id, &.{snapshotEntry("aa555a0000000101", v4, 42)});
    defer gpa.free(one);
    try testing.expectEqualStrings("lorawan-gateway-snapshot 1\nboot_id " ++ sample_boot_id ++ "\ngateway aa555a0000000101 7f000001 40000 42\nend 1\n", one);
    try testing.expect(std.mem.indexOf(u8, s, "00000000000000000000000000000001 1700 0\n") != null);
    // Upper-case hex is accepted on input.
    try decodesTo("lorawan-gateway-snapshot 1\nboot_id " ++ sample_boot_id ++ "\ngateway AA555A0000000101 7F000001 40000 42\nend 1\n", &.{snapshotEntry("aa555a0000000101", v4, 42)});
    // test_A full table of max_entries fits under max_snapshot_bytes.
    const many = try gpa.alloc(Entry, max_entries);
    defer gpa.free(many);
    const ff = Address.v(&@as([16]u8, @splat(0xff)), 65535).?;
    for (many, 0..) |*e, i| {
        var g: Gwmp.GatewayEui = undefined;
        std.mem.writeInt(u64, &g.bytes, i, .big);
        e.* = .{ .gateway = g, .address = ff, .last_pull = std.math.maxInt(i64) };
    }
    const big = try encode(gpa, &@as([64]u8, @splat('f')), many);
    defer gpa.free(big);
    try testing.expect(big.len <= max_snapshot_bytes);
    const snap = (try decode(gpa, big)).ok;
    defer snap.deinit(gpa);
    try testing.expectEqual(max_entries, snap.entries.len);
}

fn line3(comptime tag: std.meta.Tag(Error)) Error {
    return @unionInit(Error, @tagName(tag), .{ .line = 3 });
}

test "gateway snapshot errors" {
    const gpa = testing.allocator;
    const too_large = try gpa.alloc(u8, max_snapshot_bytes + 1);
    defer gpa.free(too_large);
    @memset(too_large, 'x');
    try expectErr(.{ .too_large = .{ .length = max_snapshot_bytes + 1 } }, too_large);
    try expectErr(.not_a_snapshot, "");
    try expectErr(.not_a_snapshot, "something else\n");
    try expectErr(.{ .unknown_version = "2" }, "lorawan-gateway-snapshot 2\nboot_id x\nend 0\n");
    try expectErr(.{ .unknown_version = "one" }, "lorawan-gateway-snapshot one\n");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1\nboot_id \nend 0\n");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1\nboot_id a/b\nend 0\n");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1\nend 0\n");
    // encode writes an invalid test_boot ID as empty: never restorable.
    for ([_][]const u8{ "", "a\nend 0" }) |id| {
        const s = try encode(gpa, id, &sample_entries);
        defer gpa.free(s);
        try expectErr(.missing_boot_id, s);
    }
    try expectErr(line3(.bad_eui), sample_header ++ "gateway aa555a00000001 7f000001 40000 42\nend 1\n");
    try expectErr(line3(.bad_ip), sample_header ++ "gateway aa555a0000000101 7f0000 40000 42\nend 1\n");
    try expectErr(line3(.bad_ip), sample_header ++ "gateway aa555a0000000101 7f00000g 40000 42\nend 1\n");
    inline for ([_][]const u8{ "0", "65536", "-1", "+1", "x", "0x10", "999999999999" }) |p|
        try expectErr(line3(.bad_port), sample_header ++ "gateway aa555a0000000101 7f000001 " ++ p ++ " 42\nend 1\n");
    try expectErr(line3(.negative_time), sample_header ++ "gateway aa555a0000000101 7f000001 40000 -5\nend 1\n");
    const neg = try encode(gpa, sample_boot_id, &.{snapshotEntry("aa555a0000000101", v4, -1)});
    defer gpa.free(neg);
    try expectErr(line3(.negative_time), neg);
    inline for ([_][]const u8{ "x", "1.5", "9223372036854775808", "99999999999999999999", "-", "-x" }) |t|
        try expectErr(line3(.bad_time), sample_header ++ "gateway aa555a0000000101 7f000001 40000 " ++ t ++ "\nend 1\n");
    try expectErr(.{ .duplicate_eui = .{ .line = 4, .eui = "aa555a0000000101".* } }, sample_header ++ gw_line ++ gw_line ++ "end 2\n");
    try expectErr(line3(.malformed_line), sample_header ++ "gateway aa555a0000000101 7f000001 40000 42 x\nend 1\n");
    try expectErr(line3(.malformed_line), sample_header ++ "other 1\nend 0\n");
    try expectErr(line3(.malformed_line), sample_header ++ "gateway  aa555a0000000101 7f000001 40000 42\nend 1\n");
    _ = try decodeErr("a\r\nb");
    try expectErr(.truncated, sample_header ++ gw_line);
    try expectErr(.truncated, sample_header ++ gw_line ++ "end 2\n");
    try expectErr(.truncated, sample_header ++ gw_line ++ "end 1");
    try expectErr(.truncated, sample_header ++ "end 0\n" ++ gw_line);
    try expectErr(.truncated, sample_header ++ "end 0\n\n");
    var many: std.Io.Writer.Allocating = .init(gpa);
    defer many.deinit();
    try many.writer.writeAll(sample_header);
    for (0..max_entries + 1) |i| try many.writer.print("gateway {x:0>16} 7f000001 1 1\n", .{i});
    try many.writer.print("end {d}\n", .{max_entries + 1});
    try expectErr(.{ .too_many_entries = .{ .max = max_entries } }, many.written());
    for ([_]Error{
        .{ .too_large = .{ .length = 1 } },   .not_a_snapshot,                                          .{ .unknown_version = "2" },
        .missing_boot_id,                     .{ .malformed_line = .{ .line = 1 } },                    .{ .bad_eui = .{ .line = 1 } },
        .{ .bad_ip = .{ .line = 1 } },        .{ .bad_port = .{ .line = 1 } },                          .{ .bad_time = .{ .line = 1 } },
        .{ .negative_time = .{ .line = 1 } }, .{ .duplicate_eui = .{ .line = 1, .eui = @splat('x') } }, .{ .too_many_entries = .{ .max = 1 } },
        .truncated,
    }) |e| {
        var b: [128]u8 = undefined;
        try testing.expect((try std.fmt.bufPrint(&b, "{f}", .{e})).len > 0);
    }
}

/// Truncations, byte flips and random input must return, not fail.
fn neverRaises(s: []const u8) !void {
    switch (try decode(testing.allocator, s)) {
        .ok => |snap| snap.deinit(testing.allocator),
        .err => {},
    }
}

test "gateway snapshot never raises" {
    const gpa = testing.allocator;
    const s = try encode(gpa, sample_boot_id, &sample_entries);
    defer gpa.free(s);
    // Every proper prefix is rejected.
    for (0..s.len) |i| _ = try decodeErr(s[0..i]);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    const b = try gpa.dupe(u8, s);
    defer gpa.free(b);
    for (0..5000) |_| {
        @memcpy(b, s);
        for (0..1 + r.uintLessThan(usize, 4)) |_| b[r.uintLessThan(usize, b.len)] = r.int(u8);
        try neverRaises(b);
    }
    var buf: [300]u8 = undefined;
    for (0..2000) |_| {
        const n = r.uintLessThan(usize, 300);
        r.bytes(buf[0..n]);
        try neverRaises(buf[0..n]);
    }
}

// PORT STATUS
// source: test/lorawan/gateway_snapshot_test.ml
// status: complete
// divergences: random corpora use `std.Random.DefaultPrng` seeded 0x5eed.
