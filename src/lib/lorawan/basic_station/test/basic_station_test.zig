//! Port of test/basic_station/basic_station_test.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const yojson = @import("../../../compat/yojson.zig");
const Json = yojson.Value;
const B = @import("../../basic_station.zig");
const Phy = @import("../../codec.zig").PhyPayload;
const DecodeError = B.DecodeError;

fn rep(comptime ch: u8, comptime n: usize) [n]u8 {
    @setEvalBranchQuota(100_000);
    return @splat(ch);
}

// Verified schema fixtures. Synthetic values follow Semtech LNS 2.0.6,
// https://doc.sm.tc/station/tcproto.html, and the EUI/ID6 examples in
// https://doc.sm.tc/station/glossary.html.
const version =
    \\{"msgtype":"version","station":"2.0.6","firmware":"firmware","package":"package","model":"model","protocol":2,"features":"gps prod","extension":{"text":"escaped \" [ { / NaN ]"}}
;
const radio =
    \\"DR":5,"Freq":868100000,"upinfo":{"rctx":2,"xtime":9223372036854775807,"gpstime":0,"rssi":-73,"snr":-1.25,"fts":0}
;
const updf =
    \\{"msgtype":"updf","MHdr":64,"DevAddr":-2147483647,"FCtrl":129,"FCnt":65535,"FOpts":"02","FPort":42,"FRMPayload":"aBcD","MIC":-2147483648,"RefTime":1670000000.125,
++ radio ++ "}";
const jreq =
    \\{"msgtype":"jreq","MHdr":0,"JoinEui":"00-0F-A1-23-00-F8-01-00","DevEui":"ff-01-02-03-04-05-06-07","DevNonce":4660,"MIC":-1,
++ radio ++ "}";
const propdf = "{\"msgtype\":\"propdf\",\"FRMPayload\":\"E0ab01020304\"," ++ radio ++ "}";
const dntxed =
    \\{"msgtype":"dntxed","diid":-9223372036854775808,"DevEui":"FF-01-02-03-04-05-06-07","rctx":0,"xtime":9223372036854775807,"txtime":12.25,"gpstime":123000000,"DR":5}
;
const timesync =
    \\{"msgtype":"timesync","txtime":9223372036854775807}
;

/// `update field value raw`: removes `field` and, when `value` is given,
/// prepends it.
fn update(a: Allocator, field: []const u8, value: ?Json, raw: []const u8) ![]const u8 {
    const json = try yojson.fromString(a, raw);
    var fields: std.ArrayList(Json.Member) = .empty;
    if (value) |v| try fields.append(a, .{ .key = field, .value = v });
    for (json.assoc) |m| if (!std.mem.eql(u8, m.key, field)) try fields.append(a, m);
    return yojson.toString(a, .{ .assoc = fields.items });
}

fn decode(a: Allocator, raw: []const u8) !B.Incoming {
    return switch (try B.decodeGatewayMessage(a, B.default_limits, raw)) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("decode failed: {any}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn rejectWith(r: anytype, comptime pred: fn (DecodeError) bool) !void {
    switch (r) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| if (!pred(e)) {
            std.debug.print("unexpected rejection: {any}\n", .{e});
            return error.TestUnexpectedResult;
        },
    }
}

fn Invalid(comptime name: []const u8) type {
    return struct {
        fn f(e: DecodeError) bool {
            return e == .invalid_value and std.mem.eql(u8, e.invalid_value.field, name);
        }
    };
}
fn Wrong(comptime name: []const u8) type {
    return struct {
        fn f(e: DecodeError) bool {
            return e == .wrong_type and std.mem.eql(u8, e.wrong_type.field, name);
        }
    };
}
fn BadHex(comptime name: []const u8) type {
    return struct {
        fn f(e: DecodeError) bool {
            return e == .bad_hex and std.mem.eql(u8, e.bad_hex, name);
        }
    };
}
fn Missing(comptime name: []const u8) type {
    return struct {
        fn f(e: DecodeError) bool {
            return e == .missing_field and std.mem.eql(u8, e.missing_field, name);
        }
    };
}

test "basic station fixture messages" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = (try decode(a, version)).version;
    try testing.expectEqualStrings("2.0.6", v.station);
    try testing.expectEqual(@as(i64, 2), v.protocol);
    try testing.expectEqualStrings("gps prod", v.features);
    const nulls = (try decode(a, try update(a, "package", .null, try update(a, "firmware", .null, version)))).version;
    try testing.expectEqualStrings("", nulls.firmware);
    try testing.expectEqualStrings("", nulls.package);
    const j = (try decode(a, jreq)).jreq;
    try testing.expectEqual(@as(u8, 0), j.mhdr);
    try testing.expectEqual(@as(u64, 0x000fa12300f80100), j.join_eui);
    try testing.expectEqual(@as(u64, 0xff01020304050607), j.dev_eui);
    try testing.expectEqual(@as(u16, 4660), j.dev_nonce);
    try testing.expectEqual(@as(i32, -1), j.mic);
    try testing.expect(j.radio.ref_time == null);
    try testing.expectEqual(@as(u8, 5), j.radio.dr);
    try testing.expectEqual(@as(u32, 868100000), j.radio.freq);
    try testing.expectEqual(B.Upinfo{ .rctx = 2, .xtime = std.math.maxInt(i64), .gpstime = 0, .rssi = -73, .snr = -1.25 }, j.radio.upinfo);
    try testing.expectEqualSlices(u8, "\xe0\xab\x01\x02\x03\x04", (try decode(a, propdf)).propdf.phy_payload);
    try testing.expectEqual(B.Dntxed{ .diid = std.math.minInt(i64), .dev_eui = 0xff01020304050607, .rctx = 0, .xtime = std.math.maxInt(i64), .txtime = 12.25, .gpstime = 123000000 }, (try decode(a, dntxed)).dntxed);
    try testing.expectEqual(std.math.maxInt(i64), (try decode(a, timesync)).timesync_request.txtime);
}

fn getUpdf(a: Allocator, raw: []const u8) !B.Updf {
    return (try decode(a, raw)).updf;
}

test "basic station payload reconstruction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const up = try getUpdf(a, updf);
    try testing.expectEqual(@as(?f64, 1670000000.125), up.radio.ref_time);
    try testing.expect(up.fcnt == 65535 and up.dev_addr == @as(i32, @bitCast(@as(u32, 0x80000001))) and up.mic == std.math.minInt(i32));
    // Verified wire layout against LoRaWAN L2 1.0.4 sections 1.1 and 4.3.
    const expected = "\x40\x01\x00\x00\x80\x81\xff\xff\x02\x2a\xab\xcd\x00\x00\x00\x80";
    var buf: [255]u8 = undefined;
    const raw = B.updfToPhyPayload(up, &buf).ok;
    try testing.expectEqualSlices(u8, expected, raw);
    const parsed = Phy.decode(null, raw).ok;
    const d = parsed.payload.unconfirmed_data_up;
    try testing.expectEqual(@as(u16, 65535), d.fhdr.fcnt16);
    try testing.expectEqualSlices(u8, "\x02", d.fhdr.fopts);
    try testing.expectEqual(@as(?u8, 42), d.fport);
    try testing.expectEqualSlices(u8, "\xab\xcd", d.frm_payload);
    var enc: [255]u8 = undefined;
    try testing.expectEqualSlices(u8, raw, Phy.encode(parsed, &enc));
    const reserved = try getUpdf(a, try update(a, "MHdr", .{ .int = 132 }, updf));
    var buf2: [255]u8 = undefined;
    const raw2 = B.updfToPhyPayload(reserved, &buf2).ok;
    try testing.expectEqual(@as(u8, 0x84), raw2[0]);
    try testing.expectEqualSlices(u8, expected[1..], raw2[1..]);
    const no_port = try getUpdf(a, try update(a, "FRMPayload", .{ .string = "" }, try update(a, "FPort", .{ .int = -1 }, updf)));
    try testing.expect(no_port.fport == null);
    const raw3 = B.updfToPhyPayload(no_port, &buf).ok;
    try testing.expectEqualSlices(u8, raw3, Phy.encode(Phy.decode(null, raw3).ok, &enc));
}

test "basic station discovery" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accepted = [_]struct { []const u8, u64 }{
        .{ "{\"router\":\"f:a123:f8:100\",\"extra\":true}", 0x000fa12300f80100 },
        .{ "{\"router\":\"::a:b\"}", 0xa000b },
        .{ "{\"router\":\"1::\"}", 0x0001000000000000 },
        .{ "{\"router\":\"f::1\"}", 0x000f000000000001 },
        .{ "{\"router\":\"00-0F-A1-23-00-F8-01-00\"}", 0x000fa12300f80100 },
        .{ "{\"router\":18446744073709551615}", std.math.maxInt(u64) },
        .{ "{\"router\":-1}", std.math.maxInt(u64) },
    };
    for (accepted) |case| {
        const got = (try B.decodeRouterInfoRequest(a, B.default_limits, case[0])).ok.router;
        try testing.expectEqual(case[1], got);
    }
    const rejected = [_][]const u8{
        "{\"router\":\"f:1:\"}",      "{\"router\":\"::1::2\"}",           "{\"router\":\"1:2:3:4::\"}",
        "{\"router\":\"0xA:0:0:1\"}", "{\"router\":18446744073709551616}",
    };
    for (rejected) |wire| try rejectWith(try B.decodeRouterInfoRequest(a, B.default_limits, wire), Invalid("router").f);
}

fn fieldError(a: Allocator, fixture: []const u8, field: []const u8, value: ?Json, comptime pred: fn (DecodeError) bool) !void {
    try rejectWith(try B.decodeGatewayMessage(a, B.default_limits, try update(a, field, value, fixture)), pred);
}

fn phyError(e: DecodeError) bool {
    return e == .invalid_phy_payload;
}
fn unsupportedMajor1(e: DecodeError) bool {
    return e == .invalid_phy_payload and e.invalid_phy_payload == .unsupported_major and e.invalid_phy_payload.unsupported_major == 1;
}
fn unknownDnmsg(e: DecodeError) bool {
    return e == .unknown_msgtype and std.mem.eql(u8, e.unknown_msgtype, "dnmsg");
}
fn invalidJson(e: DecodeError) bool {
    return e == .invalid_json;
}

test "basic station validation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try fieldError(a, version, "firmware", null, Missing("firmware").f);
    try fieldError(a, version, "protocol", .{ .int = 3 }, Invalid("protocol").f);
    try fieldError(a, jreq, "JoinEui", .{ .int = 1 }, Wrong("JoinEui").f);
    try fieldError(a, jreq, "DevNonce", .{ .int = 65536 }, Invalid("DevNonce").f);
    try fieldError(a, jreq, "DevEui", .{ .string = "00-0F-A1-23-00-F8-01-G0" }, BadHex("DevEui").f);
    try fieldError(a, updf, "DR", .{ .int = 16 }, Invalid("DR").f);
    try fieldError(a, updf, "Freq", .{ .int = 0 }, Invalid("Freq").f);
    try fieldError(a, updf, "FCnt", .{ .int = -1 }, Invalid("FCnt").f);
    try fieldError(a, updf, "FCnt", .{ .int = 65536 }, Invalid("FCnt").f);
    try fieldError(a, updf, "DevAddr", .{ .int = 2147483648 }, Invalid("DevAddr").f);
    try fieldError(a, updf, "DevAddr", .{ .string = "80000001" }, Wrong("DevAddr").f);
    try fieldError(a, updf, "MIC", .{ .int = -2147483649 }, Invalid("MIC").f);
    try fieldError(a, updf, "FOpts", .{ .string = "a" }, BadHex("FOpts").f);
    try fieldError(a, updf, "FOpts", .{ .string = "" }, Invalid("FCtrl").f);
    try fieldError(a, updf, "FPort", .{ .int = 256 }, Invalid("FPort").f);
    try fieldError(a, updf, "FPort", .{ .int = -1 }, Invalid("FRMPayload").f);
    try fieldError(a, updf, "FPort", .{ .int = 0 }, phyError);
    try fieldError(a, updf, "MHdr", .{ .int = 96 }, Invalid("MHdr").f);
    try fieldError(a, updf, "MHdr", .{ .int = 65 }, unsupportedMajor1);
    try fieldError(a, updf, "FRMPayload", .{ .string = &rep('a', 484) }, Invalid("FRMPayload").f);
    // The LNS does not use Base64 in these fields.
    try fieldError(a, propdf, "FRMPayload", .{ .string = "3q0=" }, BadHex("FRMPayload").f);
    try fieldError(a, propdf, "FRMPayload", .{ .string = "xx?=" }, BadHex("FRMPayload").f);
    try fieldError(a, updf, "upinfo", .{ .assoc = &.{} }, Missing("upinfo.rctx").f);
    try fieldError(a, updf, "upinfo", .null, Wrong("upinfo").f);
    try fieldError(a, dntxed, "gpstime", .{ .int = -1 }, Invalid("gpstime").f);
    try fieldError(a, timesync, "txtime", .{ .float = 1 }, Wrong("txtime").f);
    try fieldError(a, timesync, "txtime", .{ .intlit = "9223372036854775808" }, Invalid("txtime").f);
    try fieldError(a, dntxed, "txtime", .{ .intlit = "1e999" }, Invalid("txtime").f);
    try rejectWith(try B.decodeGatewayMessage(a, B.default_limits, "{\"msgtype\":\"dnmsg\"}"), unknownDnmsg);
    for ([_][]const u8{ "{", "{/* comment */}", "{\"extension\":NaN}", "{\"msgtype\":\"timesync\"}{}" }) |raw| {
        try rejectWith(try B.decodeGatewayMessage(a, B.default_limits, raw), invalidJson);
    }
}

test "basic station limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exact: B.Limits = .{ .max_bytes = timesync.len, .max_depth = 1 };
    _ = (try B.decodeGatewayMessage(a, exact, timesync)).ok;
    const too_large = (try B.decodeGatewayMessage(a, .{ .max_bytes = timesync.len - 1, .max_depth = 1 }, timesync)).err;
    try testing.expectEqual(timesync.len, too_large.too_large.length);
    try testing.expectEqual(timesync.len - 1, too_large.too_large.max);
    const deep = (try B.decodeGatewayMessage(a, .{ .max_bytes = 512, .max_depth = 2 }, "{\"msgtype\":\"timesync\",\"txtime\":0,\"ignored\":[{\"x\":0}]}")).err;
    try testing.expectEqual(@as(usize, 2), deep.too_deep.max);
    const nested = "{\"router\":0,\"extra\":" ++ &rep('[', 1000) ++ "0" ++ &rep(']', 1000) ++ "}";
    try testing.expectEqual(@as(usize, 16), (try B.decodeRouterInfoRequest(a, B.default_limits, nested)).err.too_deep.max);
    const oversized = &rep(' ', B.default_limits.max_bytes + 1);
    try testing.expect((try B.decodeRouterInfoRequest(a, B.default_limits, oversized)).err == .too_large);
}

/// `Yojson.Safe.sort` then structural equality.
fn sortedEqual(a: Allocator, x: Json, y: Json) !bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .assoc => |xs| {
            const ys = y.assoc;
            if (xs.len != ys.len) return false;
            for (xs) |m| {
                const other = y.member(m.key) orelse return false;
                if (!try sortedEqual(a, m.value, other)) return false;
            }
            return true;
        },
        .list => |xs| {
            if (xs.len != y.list.len) return false;
            for (xs, y.list) |p, q| if (!try sortedEqual(a, p, q)) return false;
            return true;
        },
        .string => |s| return std.mem.eql(u8, s, y.string),
        .intlit => |s| return std.mem.eql(u8, s, y.intlit),
        .int => |n| return n == y.int,
        .float => |f| return f == y.float,
        .bool => |b| return b == y.bool,
        .null => return true,
    }
}

fn jsonEqual(a: Allocator, label: []const u8, expected: []const u8, outgoing: B.Outgoing) !void {
    const actual = try B.encodeServerMessage(a, outgoing);
    if (!try sortedEqual(a, try yojson.fromString(a, expected), try yojson.fromString(a, actual))) {
        std.debug.print("{s}: {s}\n", .{ label, actual });
        return error.TestUnexpectedResult;
    }
}

const rates = blk: {
    var r: [16]B.DataRate = @splat(.unavailable);
    r[0] = .{ .lora = .{ .spreading_factor = 12, .bandwidth_khz = 125, .downlink_only = false } };
    r[1] = .{ .fsk = .{ .downlink_only = true } };
    break :blk r;
};
const channel: B.Channel = .{ .radio_index = 0, .if_hz = -200000 };
const multi_sf = [8]?B.Channel{ channel, null, null, null, null, null, null, null };
const chip: B.Sx1301Conf = .{
    .radio_0 = 868300000,
    .radio_1 = null,
    .chan_fsk = null,
    .chan_lora_std = .{ .channel = channel, .bandwidth_hz = 250000, .spreading_factor = 7 },
    .chan_multi_sf = &multi_sf,
};

/// Byte-exact `encode_server_message` of the OCaml fixture, captured from
/// the OCaml build (`Yojson.Safe.to_string ~std:true`).
pub const router_config_golden =
    \\{"msgtype":"router_config","NetID":[19,37],"JoinEui":[[9223372036854775808,18446744073709551615]],"hwspec":"sx1301/1","freq_range":[863000000,870000000],"DRs":[[12,125,0],[0,0,1],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0]],"sx1301_conf":[{"radio_0":{"enable":true,"freq":868300000},"radio_1":{"enable":false},"chan_FSK":{"enable":false},"chan_Lora_std":{"enable":true,"radio":0,"if":-200000,"bandwidth":250000,"spread_factor":7},"chan_multiSF_0":{"enable":true,"radio":0,"if":-200000},"chan_multiSF_1":{"enable":false},"chan_multiSF_2":{"enable":false},"chan_multiSF_3":{"enable":false},"chan_multiSF_4":{"enable":false},"chan_multiSF_5":{"enable":false},"chan_multiSF_6":{"enable":false},"chan_multiSF_7":{"enable":false}}],"region":"EU868","max_eirp":14.0,"bcning":{"DR":3,"layout":[2,8,17],"freqs":[869525000]},"nocca":false,"nodc":false,"nodwell":false}
;

test "basic station router config" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = (try B.routerConfig(a, .{
        .net_ids = &.{ 19, 37 },
        .join_eui_ranges = &.{.{ 0x8000000000000000, std.math.maxInt(u64) }},
        .region = "EU868",
        .max_eirp = 14,
        .beacon = .{ .dr = 3, .layout = .{ 2, 8, 17 }, .freqs = &.{869525000} },
        .nocca = false,
        .nodc = false,
        .nodwell = false,
        .freq_range = .{ 863000000, 870000000 },
        .data_rates = &rates,
        .concentrators = &.{chip},
    })).ok;
    try jsonEqual(a, "router_config",
        \\{"msgtype":"router_config","NetID":[19,37],"JoinEui":[[9223372036854775808,18446744073709551615]],
        \\  "region":"EU868","max_eirp":14.0,"hwspec":"sx1301/1","freq_range":[863000000,870000000],
        \\  "DRs":[[12,125,0],[0,0,1],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],
        \\         [-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0]],
        \\  "sx1301_conf":[{"radio_0":{"enable":true,"freq":868300000},"radio_1":{"enable":false},
        \\    "chan_FSK":{"enable":false},
        \\    "chan_Lora_std":{"enable":true,"radio":0,"if":-200000,"bandwidth":250000,"spread_factor":7},
        \\    "chan_multiSF_0":{"enable":true,"radio":0,"if":-200000},"chan_multiSF_1":{"enable":false},
        \\    "chan_multiSF_2":{"enable":false},"chan_multiSF_3":{"enable":false},
        \\    "chan_multiSF_4":{"enable":false},"chan_multiSF_5":{"enable":false},
        \\    "chan_multiSF_6":{"enable":false},"chan_multiSF_7":{"enable":false}}],
        \\  "bcning":{"DR":3,"layout":[2,8,17],"freqs":[869525000]},"nocca":false,"nodc":false,"nodwell":false}
    , .{ .router_config = config });
    try testing.expectEqualStrings(router_config_golden, try B.encodeServerMessage(a, .{ .router_config = config }));

    const default = (try B.routerConfig(a, .{ .freq_range = .{ 863000000, 870000000 }, .data_rates = &rates, .concentrators = &.{chip} })).ok;
    const json = try yojson.fromString(a, try B.encodeServerMessage(a, .{ .router_config = default }));
    try testing.expect(json.member("NetID").? == .null);
    try testing.expect(json.member("JoinEui").? == .null);
    try rejectWith(try B.routerConfig(a, .{ .freq_range = .{ 863000000, 870000000 }, .data_rates = &.{}, .concentrators = &.{chip} }), Invalid("DRs").f);
    var no_channels = chip;
    no_channels.chan_multi_sf = &.{};
    try rejectWith(try B.routerConfig(a, .{ .freq_range = .{ 863000000, 870000000 }, .data_rates = &rates, .concentrators = &.{no_channels} }), Invalid("sx1301_conf").f);
    try rejectWith(try B.routerConfig(a, .{ .join_eui_ranges = &.{.{ std.math.maxInt(u64), 0 }}, .freq_range = .{ 863000000, 870000000 }, .data_rates = &rates, .concentrators = &.{chip} }), Invalid("JoinEui").f);
}

fn downlink(a: Allocator, timing: B.DownlinkTiming) !B.Outgoing {
    return .{ .dnmsg = (try B.dnmsg(a, 0xff01020304050607, std.math.maxInt(i64), 255, timing, "\x60\x00\xff")).ok };
}

test "basic station other outgoing fixtures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rx1: B.RxWindow = .{ .dr = 5, .freq = 868100000 };
    const rx2: B.RxWindow = .{ .dr = 0, .freq = 869525000 };
    const common =
        \\"msgtype":"dnmsg","DevEui":"FF-01-02-03-04-05-06-07","diid":9223372036854775807,"pdu":"6000FF","priority":255,
    ;
    const cases = [_]struct { []const u8, B.DownlinkTiming }{
        .{ "\"dC\":0,\"RxDelay\":1,\"RX1DR\":5,\"RX1Freq\":868100000,\"xtime\":12,\"rctx\":2", .{ .class_a = .{ .rx_delay = 1, .windows = .{ .rx1 = rx1 }, .xtime = 12, .rctx = 2 } } },
        .{ "\"dC\":0,\"RxDelay\":1,\"RX2DR\":0,\"RX2Freq\":869525000,\"xtime\":12,\"rctx\":2", .{ .class_a = .{ .rx_delay = 1, .windows = .{ .rx2 = rx2 }, .xtime = 12, .rctx = 2 } } },
        .{ "\"dC\":2,\"RxDelay\":1,\"RX1DR\":5,\"RX1Freq\":868100000,\"RX2DR\":0,\"RX2Freq\":869525000,\"xtime\":12,\"rctx\":2", .{ .class_c_reply = .{ .rx_delay = 1, .rx1 = rx1, .rx2 = rx2, .xtime = 12, .rctx = 2 } } },
        .{ "\"dC\":2,\"RX2DR\":0,\"RX2Freq\":869525000", .{ .class_c = .{ .rx2 = rx2, .rctx = null } } },
        .{ "\"dC\":1,\"DR\":5,\"Freq\":868100000,\"gpstime\":9007199254740993,\"rctx\":2", .{ .class_b = .{ .window = rx1, .gpstime = 9007199254740993, .rctx = 2 } } },
    };
    for (cases) |case| try jsonEqual(a, "dnmsg", try std.mem.concat(a, u8, &.{ "{", common, case[0], "}" }), try downlink(a, case[1]));
    // Byte order as the OCaml build writes it.
    try testing.expectEqualStrings(
        \\{"msgtype":"dnmsg","DevEui":"FF-01-02-03-04-05-06-07","diid":9223372036854775807,"pdu":"6000FF","priority":255,"dC":0,"RxDelay":1,"xtime":12,"rctx":2,"RX1DR":5,"RX1Freq":868100000}
    , try B.encodeServerMessage(a, try downlink(a, cases[0][1])));
    try testing.expectEqualStrings(
        \\{"msgtype":"dnmsg","DevEui":"FF-01-02-03-04-05-06-07","diid":9223372036854775807,"pdu":"6000FF","priority":255,"dC":1,"gpstime":9007199254740993,"DR":5,"Freq":868100000,"rctx":2}
    , try B.encodeServerMessage(a, try downlink(a, cases[4][1])));
    const class_c: B.DownlinkTiming = .{ .class_c = .{ .rx2 = rx2, .rctx = null } };
    try rejectWith(try B.dnmsg(a, 0, 1, 0, class_c, "\x60"), Invalid("DevEui").f);
    try rejectWith(try B.dnmsg(a, 1, 1, 0, .{ .class_c = .{ .rx2 = .{ .dr = 16, .freq = rx2.freq }, .rctx = null } }, "\x60"), Invalid("RX2DR").f);
    try rejectWith(try B.dnmsg(a, 1, 1, 0, class_c, &rep('a', 256)), Invalid("pdu").f);
    try jsonEqual(a, "timesync response", "{\"msgtype\":\"timesync\",\"txtime\":9223372036854775807,\"gpstime\":9007199254740993}", .{ .timesync_response = B.timesyncResponse(std.math.maxInt(i64), 9007199254740993).ok });
    try rejectWith(B.timesyncResponse(0, -1), Invalid("gpstime").f);
    try testing.expectEqualStrings(
        \\{"router":"f:a123:f8:100","muxs":"0:0:0:1","uri":"wss://example.invalid/lns"}
    , try B.encodeServerMessage(a, .{ .router_info = .{ .router_endpoint = .{ .router = 0x000fa12300f80100, .muxs = 1, .uri = "wss://example.invalid/lns" } } }));
    try testing.expectEqualStrings(
        \\{"router":"0:0:0:1","error":"unknown router"}
    , try B.encodeServerMessage(a, .{ .router_info = .{ .router_error = .{ .router = 1, .@"error" = "unknown router" } } }));
}

// PORT STATUS
// source: test/basic_station/basic_station_test.ml
// status: complete
// divergences: `Json.sort` comparison → `sortedEqual`; adds byte-exact
//   checks of the encodings against output captured from the OCaml build.
