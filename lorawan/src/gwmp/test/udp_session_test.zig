//! Port of test/lorawan/udp_session_test.ml. The Zig session is mutable:
//! where the OCaml test reuses an earlier state value, this port `clone`s.

const std = @import("std");
const testing = std.testing;
const Gwmp = @import("../gwmp.zig");
const S = @import("../udp_session.zig");
const Session = S.Session;
const Address = S.Address;
const GatewayEui = Gwmp.GatewayEui;

fn eui(comptime hex: []const u8) GatewayEui {
    return GatewayEui.ofHex(hex).?;
}
const gw1 = eui("aa555a0000000101");
const gw2 = eui("aa555a0000000202");
const gw3 = eui("aa555a0000000303");
const gw4 = eui("aa555a0000000404");

fn addr(port: i64) Address {
    return Address.v("\x7f\x00\x00\x01", port).?;
}

fn sec(n: i64) S.Time {
    return n * 1_000_000_000;
}
const timeout = sec(30);

const FreshOptions = struct { allowlist: ?[]const GatewayEui = null, max_gateways: u32 = 16 };

fn fresh(o: FreshOptions) !Session {
    return Session.create(testing.allocator, .{ .allowlist = o.allowlist, .gateway_timeout_ns = timeout, .max_gateways = o.max_gateways });
}

const txpk = "{\"txpk\":{\"imme\":true,\"data\":\"YA==\"}}";
const rxpk = "{\"rxpk\":[{\"tmst\":1,\"data\":\"QAE=\"}]}";

/// Encoded datagrams live in a per-test arena.
var dg_buf: [256]u8 = undefined;
var dg_used: usize = 0;

fn encode(p: Gwmp.Packet) []const u8 {
    var w: std.Io.Writer = .fixed(dg_buf[dg_used..]);
    Gwmp.write(&w, p) catch unreachable;
    const out = w.buffered();
    dg_used += out.len;
    if (dg_used > dg_buf.len - 128) dg_used = 0;
    return out;
}

fn pushData(t: Gwmp.Token, gw: GatewayEui) []const u8 {
    return encode(.{ .push_data = .{ .token = t, .gateway = gw, .json = rxpk } });
}

fn pullData(t: Gwmp.Token, gw: GatewayEui) []const u8 {
    return encode(.{ .pull_data = .{ .token = t, .gateway = gw } });
}

fn txAck(gw: GatewayEui) []const u8 {
    return encode(.{ .tx_ack = .{ .token = 7, .gateway = gw, .json = "" } });
}

fn pull(s: *Session, now: S.Time, source: Address, gw: GatewayEui) void {
    _ = s.handle(now, source, pullData(0x4321, gw));
}

fn expectAddress(expected: ?Address, got: ?Address) !void {
    if (expected) |e| {
        try testing.expect(got != null and got.?.eql(e));
    } else try testing.expect(got == null);
}

fn expectFmt(expected: []const u8, value: anytype) !void {
    var b: [128]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&b, "{f}", .{value}));
}

test "udp session address" {
    try expectFmt("127.0.0.1:1700", addr(1700));
    const v6 = Address.v(&(@as([15]u8, @splat(0)) ++ [_]u8{1}), 9).?;
    try expectFmt("[0:0:0:0:0:0:0:1]:9", v6);
    try testing.expect(Address.v("abc", 1) == null);
    try testing.expect(Address.v("\x7f\x00\x00\x01", 65536) == null);
    try testing.expect(Address.v("\x7f\x00\x00\x01", -1) == null);
    try testing.expect(addr(5).eql(addr(5)));
    try testing.expect(!addr(5).eql(addr(6)));
}

test "udp session create rejects" {
    try testing.expectError(error.InvalidArgument, Session.create(testing.allocator, .{ .gateway_timeout_ns = 0, .max_gateways = 1 }));
    try testing.expectError(error.InvalidArgument, Session.create(testing.allocator, .{ .gateway_timeout_ns = 1, .max_gateways = 0 }));
}

test "udp session push ack" {
    var s = try fresh(.{});
    defer s.deinit();
    const source = addr(40000);
    const step = s.handle(sec(1), source, pushData(0xBEEF, gw1));
    const r = step.reply.?;
    try testing.expect(r.destination.eql(source));
    try testing.expectEqualSlices(u8, "\x02\xBE\xEF\x01", &r.datagram);
    try testing.expect(Gwmp.decode(&r.datagram).ok.eql(.{ .push_ack = .{ .token = 0xBEEF } }));
    const u = step.uplink.?.push_data;
    try testing.expect(u.gateway.eql(gw1) and u.source.eql(source) and u.received_at == sec(1));
    try testing.expect(step.observed.?.kind == .push_data and step.observed.?.gateway.eql(gw1));
    try testing.expectEqualStrings(rxpk, u.json);
    // PUSH_DATA does not open a downlink path.
    try testing.expectEqual(0, s.gatewayCount());
    try testing.expectEqual(1, s.counters.push_data);
}

test "udp session pull ack" {
    var s = try fresh(.{});
    defer s.deinit();
    const source = addr(40001);
    const step = s.handle(sec(1), source, pullData(0x0001, gw1));
    try testing.expect(step.reply.?.destination.eql(source));
    try testing.expectEqualSlices(u8, "\x02\x00\x01\x04", &step.reply.?.datagram);
    try testing.expect(step.uplink == null);
    try expectAddress(source, s.gatewayAddress(sec(1), gw1));
    try testing.expect(step.observed.?.kind == .pull_data and step.observed.?.source.eql(source));
    try testing.expectEqual(1, s.counters.pull_data);
}

test "udp session tx ack" {
    var s = try fresh(.{});
    defer s.deinit();
    const step = s.handle(sec(2), addr(1), txAck(gw1));
    try testing.expect(step.reply == null);
    const u = step.uplink.?.tx_ack;
    try testing.expectEqual(@as(Gwmp.Token, 7), u.token);
    try testing.expectEqualStrings("", u.json);
    try testing.expect(step.observed.?.kind == .tx_ack);
    try testing.expectEqual(1, s.counters.tx_ack);
}

test "udp session refresh and expiry" {
    var s = try fresh(.{});
    defer s.deinit();
    const a1 = addr(50000);
    const a2 = addr(50001);
    pull(&s, sec(0), a1, gw1);
    try expectAddress(a1, s.gatewayAddress(timeout, gw1));
    try expectAddress(null, s.gatewayAddress(timeout + 1, gw1));
    // A new PULL_DATA refreshes the time and replaces the address.
    pull(&s, sec(20), a2, gw1);
    try testing.expectEqual(1, s.gatewayCount());
    try expectAddress(a2, s.gatewayAddress(sec(45), gw1));
    try expectAddress(null, s.gatewayAddress(sec(51), gw1));
    try expectAddress(null, s.gatewayAddress(sec(20), gw2));
}

test "udp session table bound" {
    var s = try fresh(.{ .max_gateways = 2 });
    defer s.deinit();
    pull(&s, sec(0), addr(1), gw1);
    pull(&s, sec(1), addr(2), gw2);
    // Full, and nothing is stale: the new gateway is rejected but acked.
    const step = s.handle(sec(2), addr(3), pullData(0x4321, gw3));
    try testing.expect(step.reply != null);
    try testing.expectEqual(2, s.gatewayCount());
    try expectAddress(null, s.gatewayAddress(sec(2), gw3));
    try expectAddress(addr(1), s.gatewayAddress(sec(2), gw1));
    try testing.expectEqual(1, s.counters.gateway_table_full);
    // Known gateways can still refresh while the table is full.
    pull(&s, sec(25), addr(11), gw2);
    try expectAddress(addr(11), s.gatewayAddress(sec(25), gw2));
    // Once gw1 is stale, a new gateway evicts it.
    pull(&s, sec(31), addr(3), gw3);
    try testing.expectEqual(2, s.gatewayCount());
    try expectAddress(addr(3), s.gatewayAddress(sec(31), gw3));
    try expectAddress(addr(11), s.gatewayAddress(sec(31), gw2));
    try testing.expectEqual(1, s.counters.gateway_table_full);
}

test "udp session downlink" {
    var s = try fresh(.{});
    defer s.deinit();
    var buf: S.DownlinkBuffer = undefined;
    try testing.expect(s.downlink(sec(0), gw1, txpk, &buf).err == .unknown_gateway);
    // PUSH_DATA alone is not enough.
    _ = s.handle(sec(0), addr(9), pushData(0x1234, gw1));
    try testing.expect(s.downlink(sec(0), gw1, txpk, &buf).err == .unknown_gateway);
    const source = addr(50010);
    pull(&s, sec(0), source, gw1);
    const d = s.downlink(sec(10), gw1, txpk, &buf).ok;
    try testing.expect(d.destination.eql(source));
    const p = Gwmp.decode(d.datagram).ok.pull_resp;
    try testing.expectEqualStrings(txpk, p.json);
    try testing.expectEqual(@as(Gwmp.Token, 0), p.token);
    // OCaml discards the state after this second downlink.
    var copy = try s.clone();
    defer copy.deinit();
    try testing.expectEqual(@as(Gwmp.Token, 1), Gwmp.decode(copy.downlink(sec(10), gw1, txpk, &buf).ok.datagram).ok.token());
    try testing.expectEqual(sec(31), s.downlink(sec(31), gw1, txpk, &buf).err.stale_gateway.age_ns);
    try testing.expect(s.downlink(sec(1), gw1, "", &buf).err == .empty_payload);
    const big: [Gwmp.max_json_bytes + 1]u8 = @splat('x');
    try testing.expectEqual(Gwmp.max_json_bytes + 1, s.downlink(sec(1), gw1, &big, &buf).err.payload_too_large.length);
    try testing.expectEqual(1, s.counters.downlinks);
}

test "udp session counters" {
    var s = try fresh(.{});
    defer s.deinit();
    const src = addr(1);
    for ([_][]const u8{
        "",
        "\x01\x00\x00\x00",
        "\x02\x00\x00\x00short",
        encode(.{ .push_ack = .{ .token = 1 } }),
        encode(.{ .pull_ack = .{ .token = 1 } }),
        encode(.{ .pull_resp = .{ .token = 1, .json = txpk } }),
        pushData(0x1234, gw1),
    }) |d| _ = s.handle(sec(0), src, d);
    s.recordDroppedUplink();
    s.recordDroppedUplink();
    const c = s.counters;
    try testing.expectEqual(7, c.datagrams);
    try testing.expectEqual(3, c.decode_errors);
    try testing.expectEqual(3, c.unexpected_packets);
    try testing.expectEqual(1, c.push_data);
    try testing.expectEqual(2, c.uplinks_dropped);
    // Bad datagrams get no reply and no uplink.
    const step = s.handle(sec(0), src, "\x02");
    try testing.expect(step.reply == null and step.uplink == null);
}

fn firstRejection(gw: GatewayEui, step: S.Step) !bool {
    const r = step.rejected.?;
    try testing.expect(r.gateway.eql(gw));
    return r.first;
}

test "udp session allowlist" {
    var s = try fresh(.{ .allowlist = &.{gw1} });
    defer s.deinit();
    try testing.expect(s.allowlist != null and s.allowlist.?.count() == 1 and s.allowlist.?.contains(gw1));
    try testing.expect(s.isAllowed(gw1));
    try testing.expect(!s.isAllowed(gw2));
    {
        var open = try fresh(.{});
        defer open.deinit();
        try testing.expect(open.isAllowed(gw2));
    }
    const src = addr(41000);
    // Allowed gateway: every packet type behaves as without an allowlist.
    var step = s.handle(sec(1), src, pushData(0x0A0B, gw1));
    try testing.expectEqualSlices(u8, "\x02\x0A\x0B\x01", &step.reply.?.datagram);
    try testing.expect(step.rejected == null and step.uplink != null);
    step = s.handle(sec(1), src, pullData(0x0C0D, gw1));
    try testing.expectEqualSlices(u8, "\x02\x0C\x0D\x04", &step.reply.?.datagram);
    try testing.expect(step.rejected == null);
    try expectAddress(src, s.gatewayAddress(sec(1), gw1));
    step = s.handle(sec(1), src, txAck(gw1));
    try testing.expect(step.reply == null and step.uplink != null and step.rejected == null);
    // Rejected gateway: no reply, no uplink, no table entry, for every type.
    const bad = addr(41001);
    step = s.handle(sec(2), bad, pushData(0x1234, gw2));
    try testing.expect(step.reply == null and step.uplink == null);
    try testing.expect(try firstRejection(gw2, step));
    step = s.handle(sec(2), bad, pullData(0x4321, gw2));
    try testing.expect(step.reply == null and step.uplink == null);
    try testing.expect(!try firstRejection(gw2, step));
    try expectAddress(null, s.gatewayAddress(sec(2), gw2));
    try testing.expectEqual(1, s.gatewayCount());
    step = s.handle(sec(2), bad, txAck(gw2));
    try testing.expect(step.reply == null and step.uplink == null);
    try testing.expect(!try firstRejection(gw2, step));
    // Another unknown EUI gets its own first warning.
    try testing.expect(try firstRejection(gw3, s.handle(sec(2), bad, pushData(0x1234, gw3))));
    // A PULL_DATA claiming gw2 from gw1's address does not touch gw1's entry.
    _ = s.handle(sec(3), bad, pullData(0x4321, gw2));
    try expectAddress(src, s.gatewayAddress(sec(3), gw1));
    const c = s.counters;
    try testing.expectEqual(5, c.rejected_gateways);
    try testing.expect(c.push_data == 1 and c.pull_data == 1 and c.tx_ack == 1);
    try testing.expectEqual(8, c.datagrams);
    try testing.expectEqual(0, c.gateway_table_full);
    // Downlinks: allowed gateway works, others are refused up front.
    var buf: S.DownlinkBuffer = undefined;
    try testing.expect(s.downlink(sec(3), gw1, txpk, &buf) == .ok);
    try testing.expect(s.downlink(sec(3), gw2, txpk, &buf).err == .gateway_not_allowed);
    // An empty allowlist rejects everyone.
    var none = try fresh(.{ .allowlist = &.{} });
    defer none.deinit();
    step = none.handle(0, src, pullData(0x4321, gw1));
    try testing.expect(step.reply == null and step.rejected != null);
}

test "udp session rejection memory bound" {
    // At most max_gateways distinct EUIs get a "first" rejection.
    var s = try fresh(.{ .allowlist = &.{gw1}, .max_gateways = 2 });
    defer s.deinit();
    const src = addr(1);
    var firsts: usize = 0;
    for (0..10) |n| {
        var gw = eui("ff00000000000000");
        gw.bytes[7] = @intCast(n);
        if (s.handle(0, src, pushData(0x1234, gw)).rejected) |r| if (r.first) {
            firsts += 1;
        };
    }
    try testing.expectEqual(2, firsts);
    try testing.expectEqual(10, s.counters.rejected_gateways);
    // The allowed gateway is still served.
    try testing.expect(s.handle(0, src, pullData(0x4321, gw1)).reply != null);
}

fn expectExport(expected: []const S.ExportEntry, s: *const Session, now: S.Time) !void {
    const got = try s.exportEntries(testing.allocator, now);
    defer testing.allocator.free(got);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expect(e.gateway.eql(g.gateway) and e.address.eql(g.address) and e.last_pull == g.last_pull);
}

fn entry(gw: GatewayEui, port: i64, t: S.Time) S.ExportEntry {
    return .{ .gateway = gw, .address = addr(port), .last_pull = t };
}

test "udp session export restore" {
    var s = try fresh(.{});
    defer s.deinit();
    pull(&s, sec(0), addr(1), gw1);
    pull(&s, sec(10), addr(2), gw2);
    _ = s.handle(sec(10), addr(9), pushData(0x1234, gw3));
    // Only fresh entries are exported, in EUI order.
    const exported = try s.exportEntries(testing.allocator, sec(20));
    defer testing.allocator.free(exported);
    try expectExport(&.{ entry(gw1, 1, sec(0)), entry(gw2, 2, sec(10)) }, &s, sec(20));
    try expectExport(&.{entry(gw2, 2, sec(10))}, &s, sec(31));
    // Round trip into a new session: downlinks work with no PULL_DATA.
    var r = try fresh(.{});
    defer r.deinit();
    try testing.expectEqual(S.RestoreStats{ .restored = 2 }, try r.restore(sec(20), exported));
    try testing.expectEqual(2, r.gatewayCount());
    try expectExport(exported, &r, sec(20));
    try testing.expectEqual(S.Counters{}, r.counters);
    var buf: S.DownlinkBuffer = undefined;
    {
        var r2 = try r.clone();
        defer r2.deinit();
        const d = r2.downlink(sec(20), gw2, txpk, &buf).ok;
        try testing.expect(d.destination.eql(addr(2)));
        try testing.expectEqual(@as(Gwmp.Token, 0), Gwmp.decode(d.datagram).ok.token());
        try testing.expectEqual(1, r2.counters.downlinks);
    }
    // Freshness keeps the original timestamp: gw1 expires at 30 s.
    try testing.expect(r.downlink(sec(31), gw1, txpk, &buf).err == .stale_gateway);
    // Restored entries are refreshed by a later PULL_DATA as usual.
    pull(&r, sec(25), addr(7), gw1);
    try expectAddress(addr(7), r.gatewayAddress(sec(50), gw1));
}

test "udp session restore filters" {
    const entries = [_]S.ExportEntry{ entry(gw1, 1, sec(5)), entry(gw2, 2, sec(1)), entry(gw3, 3, sec(100)), entry(gw4, 4, sec(9)) };
    // The new session's allowlist applies.
    var r = try fresh(.{ .allowlist = &.{ gw1, gw2, gw3 } });
    defer r.deinit();
    // gw2 (t=1) is stale at 33 with a 30 s timeout; gw3 is in the future.
    try testing.expectEqual(S.RestoreStats{ .restored = 1, .not_allowed = 1, .stale = 1, .future = 1 }, try r.restore(sec(33), &entries));
    try expectExport(&.{entry(gw1, 1, sec(5))}, &r, sec(33));
    // The new, shorter timeout judges freshness.
    var short = try Session.create(testing.allocator, .{ .gateway_timeout_ns = sec(2), .max_gateways = 16 });
    defer short.deinit();
    try testing.expectEqual(S.RestoreStats{ .restored = 1, .stale = 1, .future = 2 }, try short.restore(sec(6), &entries));
    // Exactly at the timeout is still fresh, as for PULL_DATA.
    var a = try fresh(.{});
    defer a.deinit();
    try testing.expectEqual(S.RestoreStats{ .restored = 1 }, try a.restore(sec(31), &.{entry(gw2, 2, sec(1))}));
    // Timestamp equal to now is not from the future.
    var b = try fresh(.{});
    defer b.deinit();
    try testing.expectEqual(S.RestoreStats{ .restored = 1 }, try b.restore(sec(5), &.{entry(gw1, 1, sec(5))}));
}

test "udp session restore bound and duplicates" {
    const entries = [_]S.ExportEntry{ entry(gw1, 1, sec(1)), entry(gw2, 2, sec(4)), entry(gw3, 3, sec(3)), entry(gw4, 4, sec(2)) };
    // Freshest first: gw2 and gw3 win the two slots.
    var r = try fresh(.{ .max_gateways = 2 });
    defer r.deinit();
    try testing.expectEqual(S.RestoreStats{ .restored = 2, .over_bound = 2 }, try r.restore(sec(5), &entries));
    try expectExport(&.{ entry(gw2, 2, sec(4)), entry(gw3, 3, sec(3)) }, &r, sec(5));
    try testing.expectEqual(2, r.gatewayCount());
    // The last entry for a duplicate EUI wins, even if it is older.
    var d = try fresh(.{});
    defer d.deinit();
    try testing.expectEqual(S.RestoreStats{ .restored = 2, .duplicates = 1 }, try d.restore(sec(10), &.{ entry(gw1, 1, sec(9)), entry(gw2, 2, sec(1)), entry(gw1, 5, sec(8)) }));
    try expectAddress(addr(5), d.gatewayAddress(sec(10), gw1));
    // Restoring into a table that already knows a gateway keeps the newer.
    var live = try fresh(.{});
    defer live.deinit();
    pull(&live, sec(8), addr(20), gw1);
    {
        var l = try live.clone();
        defer l.deinit();
        _ = try l.restore(sec(10), &.{entry(gw1, 1, sec(5))});
        try expectAddress(addr(20), l.gatewayAddress(sec(10), gw1));
    }
    _ = try live.restore(sec(10), &.{entry(gw1, 1, sec(9))});
    try expectAddress(addr(1), live.gatewayAddress(sec(10), gw1));
    try testing.expectEqual(1, live.gatewayCount());
    // A full table evicts stale entries for restored ones.
    var full = try fresh(.{ .max_gateways = 1 });
    defer full.deinit();
    pull(&full, sec(0), addr(1), gw1);
    try testing.expectEqual(S.RestoreStats{ .restored = 1 }, try full.restore(sec(40), &.{entry(gw2, 2, sec(39))}));
    try expectExport(&.{entry(gw2, 2, sec(39))}, &full, sec(40));
    var empty = try fresh(.{});
    defer empty.deinit();
    try testing.expectEqual(S.RestoreStats{}, try empty.restore(0, &.{}));
    try testing.expectEqual(0, empty.gatewayCount());
}

// PORT STATUS
// source: test/lorawan/udp_session_test.ml
// status: complete
// divergences: mutable session (`clone` where OCaml reuses a state);
//   `Gateway_set` equality → allowlist membership checks.
