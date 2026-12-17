//! Port of test/lorawan/gwmp_json_test.ml: realistic payloads, every error
//! case, txpk round trips, TX_ACK values and robustness on malformed input.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const J = @import("../gwmp_json.zig");
const Gwmp = @import("../gwmp.zig");
const yojson = @import("../../../compat/yojson.zig");
const Error = J.Error;

const Arena = struct {
    state: std.heap.ArenaAllocator,
    fn init() Arena {
        return .{ .state = .init(testing.allocator) };
    }
    fn deinit(self: *Arena) void {
        self.state.deinit();
    }
    fn a(self: *Arena) Allocator {
        return self.state.allocator();
    }
};

fn okOf(comptime T: type, r: @import("../../../result.zig").Result(T, Error)) !T {
    return switch (r) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected error: {f}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn b64(a: Allocator, data: []const u8) ![]u8 {
    const out = try a.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    return @constCast(std.base64.standard.Encoder.encode(out, data));
}

const payload32 = blk: {
    var p: [32]u8 = undefined;
    for (&p, 0..) |*b, i| b.* = @truncate(i * 7);
    break :blk p;
};

/// A LoRa uplink and gateway status as sent by the Semtech packet
/// forwarder, with the example's URL-safe payload replaced by a standard
/// 32-byte one.
fn loraWithStat(a: Allocator) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"rxpk":[{{"time":"2013-03-31T16:21:17.528002Z","tmst":3512348611,
        \\"chan":2,"rfch":0,"freq":866.349812,"stat":1,"modu":"LORA",
        \\"datr":"SF7BW125","codr":"4/6","rssi":-35,"lsnr":5.1,"size":32,
        \\"data":"{s}"}}],
        \\"stat":{{"time":"2014-01-12 08:59:28 GMT","lati":46.24000,"long":3.25230,
        \\"alti":145,"rxnb":2,"rxok":2,"rxfw":2,"ackr":100.0,"dwnb":2,"txnb":2}}}}
    , .{try b64(a, &payload32)});
}

const fsk_rxpk =
    \\{"rxpk":[{"time":"2013-03-31T16:21:17.530974Z","tmms":1048176095000,
    \\"tmst":3512348514,"chan":9,"rfch":1,"freq":869.1,"stat":1,"modu":"FSK",
    \\"datr":50000,"rssi":-75,"size":16,"data":"VEVTVF9QQUNLRVRfMTIzNA==",
    \\"future_field":{"nested":[1,2,3]}}]}
;

const stat_only =
    \\{"stat":{"time":"2014-01-12 08:59:28 GMT","lati":46.24,"long":3.2523,
    \\"alti":145,"rxnb":0,"rxok":0,"rxfw":0,"ackr":0,"dwnb":0,"txnb":0}}
;

fn expectEmpty(p: J.PushData) !void {
    try testing.expect(p.rxpk.len == 0 and p.stat == null);
}

fn item(a: Allocator, stat: i64, datr: []const u8, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"tmst":1,"freq":868,"chan":0,"rfch":0,"stat":{d},"modu":"LORA","datr":"{s}","codr":"4/5","rssi":-120,"lsnr":-7.25,"size":{d},"data":"{s}"}}
    , .{ stat, datr, data.len, try b64(a, data) });
}

test "gwmp json push data" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    var p = try okOf(J.PushData, try J.decodePushData(a, try loraWithStat(a)));
    try testing.expectEqual(1, p.rxpk.len);
    const r = p.rxpk[0];
    try testing.expectEqualStrings("2013-03-31T16:21:17.528002Z", r.time.?);
    try testing.expect(r.tmms == null);
    try testing.expectEqual(@as(i64, 3512348611), r.tmst);
    try testing.expect(@abs(r.freq - 866.349812) < 1e-9);
    try testing.expect(r.chan == 2 and r.rfch == 0);
    try testing.expectEqual(J.CrcStatus.crc_ok, r.stat);
    try testing.expectEqual(@as(i64, -35), r.rssi);
    try testing.expectEqualSlices(u8, &payload32, r.data);
    try testing.expectEqualDeep(J.RxModulation{ .rx_lora = .{ .data_rate = .{ .spreading_factor = .sf7, .bandwidth = .bw125 }, .coding_rate = .cr4_6, .lsnr = 5.1 } }, r.modulation);
    const s = p.stat.?;
    try testing.expectEqualStrings("2014-01-12 08:59:28 GMT", s.time.?);
    try testing.expect(s.lati.? == 46.24 and s.long.? == 3.2523);
    try testing.expectEqual(@as(?i64, 145), s.alti);
    try testing.expect(s.rxnb.? == 2 and s.rxok.? == 2 and s.rxfw.? == 2 and s.dwnb.? == 2 and s.txnb.? == 2);
    try testing.expectEqual(@as(?f64, 100), s.ackr);

    p = try okOf(J.PushData, try J.decodePushData(a, fsk_rxpk));
    try testing.expectEqual(1, p.rxpk.len);
    try testing.expectEqualDeep(J.RxModulation{ .rx_fsk = .{ .bitrate = 50000 } }, p.rxpk[0].modulation);
    try testing.expectEqual(@as(?i64, 1048176095000), p.rxpk[0].tmms);
    try testing.expectEqualStrings("TEST_PACKET_1234", p.rxpk[0].data);
    try testing.expectEqual(@as(f64, 869.1), p.rxpk[0].freq);
    try testing.expect(p.stat == null);

    p = try okOf(J.PushData, try J.decodePushData(a, stat_only));
    try testing.expectEqual(0, p.rxpk.len);
    try testing.expectEqual(@as(?f64, 0), p.stat.?.ackr); // int as float
    try expectEmpty(try okOf(J.PushData, try J.decodePushData(a, "{}")));
    try expectEmpty(try okOf(J.PushData, try J.decodePushData(a, "{\"rxpk\":[]}")));
    try expectEmpty(try okOf(J.PushData, try J.decodePushData(a, "{\"rxpk\":null,\"stat\":null}")));
    const empty_stat = (try okOf(J.PushData, try J.decodePushData(a, "{\"stat\":{}}"))).stat.?;
    try testing.expect(empty_stat.time == null and empty_stat.lati == null and empty_stat.txnb == null);

    // Several packets; CRC bad and no CRC; unpadded base64; all SF/BW.
    const multi = try std.fmt.allocPrint(a, "{{\"rxpk\":[{s},{s}]}}", .{ try item(a, -1, "SF12BW500", "ab"), try item(a, 0, "SF10BW250", "abc") });
    p = try okOf(J.PushData, try J.decodePushData(a, multi));
    try testing.expectEqual(2, p.rxpk.len);
    try testing.expectEqual(J.CrcStatus.crc_bad, p.rxpk[0].stat);
    try testing.expectEqual(J.CrcStatus.no_crc, p.rxpk[1].stat);
    try testing.expectEqual(@as(f64, 868), p.rxpk[0].freq);
    const m = p.rxpk[0].modulation.rx_lora;
    try testing.expect(m.data_rate.spreading_factor == .sf12 and m.data_rate.bandwidth == .bw500 and m.lsnr == -7.25);
    const unpadded =
        \\{"rxpk":[{"tmst":1,"freq":868.1,"chan":0,"rfch":0,"stat":1,"modu":"LORA","datr":"SF7BW125","codr":"4/5","rssi":-1,"lsnr":1,"size":1,"data":"QQ"}]}
    ;
    try testing.expectEqualStrings("A", (try okOf(J.PushData, try J.decodePushData(a, unpadded))).rxpk[0].data);
    const rates = [_]struct { []const u8, J.SpreadingFactor, J.Bandwidth }{
        .{ "SF7BW125", .sf7, .bw125 },   .{ "SF8BW250", .sf8, .bw250 },   .{ "SF9BW500", .sf9, .bw500 },
        .{ "SF10BW125", .sf10, .bw125 }, .{ "SF11BW125", .sf11, .bw125 }, .{ "SF12BW125", .sf12, .bw125 },
    };
    for (rates) |e| {
        const dr: J.LoraDataRate = .{ .spreading_factor = e[1], .bandwidth = e[2] };
        try testing.expectEqual(@as(?J.LoraDataRate, dr), J.LoraDataRate.parse(e[0]));
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(e[0], try std.fmt.bufPrint(&buf, "{f}", .{dr}));
    }
    for ([_][]const u8{ "", "SF", "SF6BW125", "SF13BW125", "SF7BW124", "SF7", "BW125", "sf7bw125", "SF7BW125 ", "SF07BW125", "SFBW125", "SF7BW" }) |bad|
        try testing.expect(J.LoraDataRate.parse(bad) == null);
}

// Error cases. `rx` builds one LoRa rxpk from (key, raw JSON) pairs; a null
// value drops the field.

const Override = struct { []const u8, ?[]const u8 };

const base_rx = [_][2][]const u8{
    .{ "tmst", "1" },          .{ "freq", "868.1" },     .{ "chan", "0" },   .{ "rfch", "0" },
    .{ "stat", "1" },          .{ "modu", "\"LORA\"" },  .{ "datr", "\"SF7BW125\"" }, .{ "codr", "\"4/5\"" },
    .{ "rssi", "-40" },        .{ "lsnr", "9.5" },       .{ "size", "3" },   .{ "data", "\"YWJj\"" },
};

fn rx(a: Allocator, overrides: []const Override) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("{\"rxpk\":[{");
    var first = true;
    for (base_rx) |kv| {
        var v: ?[]const u8 = kv[1];
        for (overrides) |o| if (std.mem.eql(u8, o[0], kv[0])) {
            v = o[1];
        };
        if (v) |value| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{s}\":{s}", .{ kv[0], value });
        }
    }
    for (overrides) |o| {
        const in_base = for (base_rx) |kv| {
            if (std.mem.eql(u8, kv[0], o[0])) break true;
        } else false;
        if (!in_base) if (o[1]) |value| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{s}\":{s}", .{ o[0], value });
        };
    }
    try w.writeAll("}]}");
    return out.toOwnedSlice();
}

const Pred = union(enum) {
    missing: []const u8,
    wrong: []const u8,
    invalid: []const u8,
    bad_base64: []const u8,
    invalid_json,
    too_large,
    size_mismatch: struct { field: []const u8, size: i64, decoded: usize },

    fn holds(p: Pred, e: Error) bool {
        return switch (p) {
            .missing => |f| e == .missing_field and std.mem.eql(u8, e.missing_field, f),
            .wrong => |f| e == .wrong_type and std.mem.eql(u8, e.wrong_type.field, f),
            .invalid => |f| e == .invalid_value and std.mem.eql(u8, e.invalid_value.field, f),
            .bad_base64 => |f| e == .bad_base64 and std.mem.eql(u8, e.bad_base64.field, f),
            .invalid_json => e == .invalid_json,
            .too_large => e == .payload_too_large,
            .size_mismatch => |s| e == .size_mismatch and std.mem.eql(u8, e.size_mismatch.field, s.field) and e.size_mismatch.size == s.size and e.size_mismatch.decoded == s.decoded,
        };
    }
};

const Decoder = enum { push_data, pull_resp, tx_ack };

fn decodeErr(a: Allocator, which: Decoder, input: []const u8) !?Error {
    return switch (which) {
        .push_data => switch (try J.decodePushData(a, input)) {
            .ok => null,
            .err => |e| e,
        },
        .pull_resp => switch (try J.decodePullResp(a, input)) {
            .ok => null,
            .err => |e| e,
        },
        .tx_ack => switch (try J.decodeTxAck(a, input)) {
            .ok => null,
            .err => |e| e,
        },
    };
}

fn expect(a: Allocator, which: Decoder, input: []const u8, pred: Pred) !void {
    const e = try decodeErr(a, which, input) orelse {
        std.debug.print("accepted: {s}\n", .{input});
        return error.TestUnexpectedResult;
    };
    if (!pred.holds(e)) {
        std.debug.print("unexpected error {f} for {s}\n", .{ e, input });
        return error.TestUnexpectedResult;
    }
}

test "gwmp json errors" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    _ = try okOf(J.PushData, try J.decodePushData(a, try rx(a, &.{})));
    // Size is checked before parsing.
    const big = try std.mem.concat(a, u8, &.{ "{", &@as([Gwmp.max_json_bytes]u8, @splat(' ')), "}" });
    const e = (try decodeErr(a, .push_data, big)).?;
    try testing.expectEqual(big.len, e.payload_too_large.length);
    try expect(a, .pull_resp, big, .too_large);
    try expect(a, .tx_ack, big, .too_large);
    const at_limit = try std.mem.concat(a, u8, &.{ "{", &@as([Gwmp.max_json_bytes - 2]u8, @splat(' ')), "}" });
    try expectEmpty(try okOf(J.PushData, try J.decodePushData(a, at_limit)));
    // Invalid JSON.
    for ([_][]const u8{ "", "{", "{\"rxpk\":[}", "nul", "{} {}", "{\"a\":1,}", "\xff" }) |s| try expect(a, .push_data, s, .invalid_json);
    // Wrong root and container types.
    try expect(a, .push_data, "[]", .{ .wrong = "$" });
    try expect(a, .push_data, "{\"rxpk\":{}}", .{ .wrong = "rxpk" });
    try expect(a, .push_data, "{\"rxpk\":[1]}", .{ .wrong = "rxpk[0]" });
    try expect(a, .push_data, "{\"stat\":[]}", .{ .wrong = "stat" });
    // Missing required fields.
    for ([_][]const u8{ "tmst", "freq", "chan", "rfch", "stat", "modu", "datr", "codr", "rssi", "lsnr", "size", "data" }) |k|
        try expect(a, .push_data, try rx(a, &.{.{ k, null }}), .{ .missing = try std.fmt.allocPrint(a, "rxpk[0].{s}", .{k}) });
    try expect(a, .push_data, try rx(a, &.{.{ "tmst", "null" }}), .{ .missing = "rxpk[0].tmst" });
    // Wrong field types.
    const wrongs = [_][2][]const u8{
        .{ "tmst", "\"1\"" }, .{ "tmst", "1.5" },  .{ "freq", "\"868.1\"" }, .{ "chan", "true" }, .{ "rfch", "[]" },
        .{ "stat", "1.0" },   .{ "modu", "1" },    .{ "datr", "7" },         .{ "codr", "5" },    .{ "rssi", "-40.5" },
        .{ "lsnr", "\"9\"" }, .{ "size", "\"3\"" }, .{ "data", "3" },        .{ "time", "0" },    .{ "tmms", "\"1\"" },
    };
    for (wrongs) |kv| try expect(a, .push_data, try rx(a, &.{.{ kv[0], kv[1] }}), .{ .wrong = try std.fmt.allocPrint(a, "rxpk[0].{s}", .{kv[0]}) });
    const stat_wrongs = [_][2][]const u8{
        .{ "time", "1" },  .{ "lati", "\"46\"" }, .{ "long", "false" }, .{ "alti", "1.5" },     .{ "rxnb", "\"2\"" },
        .{ "rxok", "[]" }, .{ "rxfw", "{}" },     .{ "ackr", "\"1\"" }, .{ "dwnb", "0.5" },     .{ "txnb", "true" },
    };
    for (stat_wrongs) |kv| try expect(a, .push_data, try std.fmt.allocPrint(a, "{{\"stat\":{{\"{s}\":{s}}}}}", .{ kv[0], kv[1] }), .{ .wrong = try std.fmt.allocPrint(a, "stat.{s}", .{kv[0]}) });
    // FSK datr must be a number, not a LoRa string.
    try expect(a, .push_data, try rx(a, &.{.{ "modu", "\"FSK\"" }}), .{ .wrong = "rxpk[0].datr" });
    // Invalid values.
    const invalids = [_][2][]const u8{
        .{ "tmst", "-1" },             .{ "tmst", "4294967296" },     .{ "tmst", "99999999999999999999" }, .{ "chan", "-1" },
        .{ "rfch", "-1" },             .{ "stat", "2" },              .{ "modu", "\"LoRa\"" },             .{ "modu", "\"GFSK\"" },
        .{ "datr", "\"SF6BW125\"" },   .{ "datr", "\"SF7BW62\"" },    .{ "datr", "\"50000\"" },            .{ "codr", "\"4/9\"" },
        .{ "codr", "\"OFF\"" },        .{ "size", "-1" },             .{ "tmms", "-5" },
    };
    for (invalids) |kv| try expect(a, .push_data, try rx(a, &.{.{ kv[0], kv[1] }}), .{ .invalid = try std.fmt.allocPrint(a, "rxpk[0].{s}", .{kv[0]}) });
    try expect(a, .push_data, try rx(a, &.{ .{ "modu", "\"FSK\"" }, .{ "datr", "0" } }), .{ .invalid = "rxpk[0].datr" });
    // tmst at the uint32 bound is fine.
    try testing.expectEqual(@as(i64, 0xFFFF_FFFF), (try okOf(J.PushData, try J.decodePushData(a, try rx(a, &.{.{ "tmst", "4294967295" }})))).rxpk[0].tmst);
    // Bad base64.
    for ([_][]const u8{ "!!!!", "YW Jj", "Y", "YWJj=", "-_-_", "QQ=", "=", "QQ===", "Q=Q=", "YWJjZ", "YWJj\\n" }) |d|
        try expect(a, .push_data, try rx(a, &.{ .{ "data", try std.fmt.allocPrint(a, "\"{s}\"", .{d}) }, .{ "size", "0" } }), .{ .bad_base64 = "rxpk[0].data" });
    // size does not match data.
    for ([_]i64{ 0, 2, 4, 255 }) |n|
        try expect(a, .push_data, try rx(a, &.{.{ "size", try std.fmt.allocPrint(a, "{d}", .{n}) }}), .{ .size_mismatch = .{ .field = "rxpk[0].size", .size = n, .decoded = 3 } });
    // The second item's error carries its index.
    const one = try rx(a, &.{});
    try expect(a, .push_data, try std.fmt.allocPrint(a, "{{\"rxpk\":[{s},{{}}]}}", .{one[9 .. one.len - 2]}), .{ .missing = "rxpk[1].tmst" });
    // Unknown fields are ignored everywhere.
    _ = try okOf(J.PushData, try J.decodePushData(a, try rx(a, &.{ .{ "rssic", "-40" }, .{ "rssis", "-41" }, .{ "foff", "-120" }, .{ "brd", "0" }, .{ "x", "{}" } })));
    try expectEmpty(try okOf(J.PushData, try J.decodePushData(a, "{\"rxpk\":[],\"future\":1}")));
    // Errors print.
    for ([_]Error{
        .{ .payload_too_large = .{ .length = 1 } },
        .{ .invalid_json = "x" },
        .{ .wrong_type = .{ .field = "a", .expected = "b" } },
        .{ .missing_field = "a" },
        .{ .invalid_value = .{ .field = "a", .reason = "b" } },
        .{ .bad_base64 = .{ .field = "a", .reason = "b" } },
        .{ .size_mismatch = .{ .field = "a", .size = 1, .decoded = 2 } },
    }) |err| try testing.expect((try std.fmt.allocPrint(a, "{f}", .{err})).len > 0);
}

const lora: J.TxModulation = .{ .tx_lora = .{ .data_rate = .{ .spreading_factor = .sf9, .bandwidth = .bw125 }, .coding_rate = .cr4_5 } };

fn keyCount(body: yojson.Value, key: []const u8) usize {
    var n: usize = 0;
    for (body.assoc) |m| {
        if (std.mem.eql(u8, m.key, key)) n += 1;
    }
    return n;
}

fn rejectsTxpk(a: Allocator, o: J.TxpkOptions, field: []const u8) !void {
    const e = (try J.txpk(a, o)).err;
    try testing.expect(e == .invalid_value);
    try testing.expectEqualStrings(field, e.invalid_value.field);
}

test "gwmp json txpk" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    const data = "\x60\x04\x03\x02\x01\x00\x00\x00\x01\x02\x03\x04";
    const cases = [_]J.TxpkOptions{
        .{ .timing = .immediate, .freq = 869.525, .rfch = 0, .modulation = lora, .powe = 27, .ipol = true, .data = data },
        .{ .timing = .{ .tmst = 0xFFFF_FFFF }, .freq = 868.1, .rfch = 1, .modulation = lora, .prea = 8, .ncrc = true, .data = data },
        .{ .timing = .{ .tmms = 1_300_000_000_123 }, .freq = 869.0, .rfch = 0, .modulation = .{ .tx_fsk = .{ .bitrate = 50000, .fdev = 25000 } }, .powe = 14, .ipol = false, .prea = 5, .ncrc = false, .data = &@as([J.max_txpk_data_bytes]u8, @splat(0xAA)) },
        .{ .timing = .{ .tmst = 0 }, .freq = 923.3, .rfch = 0, .modulation = .{ .tx_lora = .{ .data_rate = .{ .spreading_factor = .sf12, .bandwidth = .bw500 }, .coding_rate = .cr4_8 } }, .data = "x" },
    };
    for (cases) |o| {
        const t = try okOf(J.Txpk, try J.txpk(a, o));
        const json = try J.encodePullResp(a, t);
        try testing.expect((try okOf(J.Txpk, try J.decodePullResp(a, json))).eql(t));
        try testing.expect(json.len <= Gwmp.max_json_bytes);
        // size is computed and exactly one timing key is written.
        const body = (try yojson.fromString(a, json)).member("txpk").?;
        try testing.expectEqual(@as(i64, @intCast(t.data.len)), body.member("size").?.int);
        try testing.expectEqual(1, keyCount(body, "imme") + keyCount(body, "tmst") + keyCount(body, "tmms"));
        try testing.expectEqual(t.modulation == .tx_fsk, keyCount(body, "fdev") == 1);
        try testing.expectEqual(t.modulation == .tx_lora, keyCount(body, "codr") == 1);
    }
    // A known encoding.
    const known = try okOf(J.Txpk, try J.txpk(a, .{ .timing = .immediate, .freq = 869.525, .rfch = 0, .powe = 14, .modulation = lora, .data = "ab" }));
    try testing.expectEqualStrings(
        \\{"txpk":{"imme":true,"freq":869.525,"rfch":0,"powe":14,"modu":"LORA","datr":"SF9BW125","codr":"4/5","size":2,"data":"YWI="}}
    , try J.encodePullResp(a, known));
    // The constructor rejects invalid values.
    try rejectsTxpk(a, .{ .timing = .{ .tmst = -1 }, .freq = 868, .rfch = 0, .modulation = lora, .data = "a" }, "txpk.tmst");
    try rejectsTxpk(a, .{ .timing = .{ .tmst = 0x1_0000_0000 }, .freq = 868, .rfch = 0, .modulation = lora, .data = "a" }, "txpk.tmst");
    try rejectsTxpk(a, .{ .timing = .{ .tmms = -1 }, .freq = 868, .rfch = 0, .modulation = lora, .data = "a" }, "txpk.tmms");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = std.math.nan(f64), .rfch = 0, .modulation = lora, .data = "a" }, "txpk.freq");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 0, .rfch = 0, .modulation = lora, .data = "a" }, "txpk.freq");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = std.math.inf(f64), .rfch = 0, .modulation = lora, .data = "a" }, "txpk.freq");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = -1, .modulation = lora, .data = "a" }, "txpk.rfch");
    try rejectsTxpk(a, .{ .prea = 0, .timing = .immediate, .freq = 868, .rfch = 0, .modulation = lora, .data = "a" }, "txpk.prea");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = .{ .tx_fsk = .{ .bitrate = 0, .fdev = 1 } }, .data = "a" }, "txpk.datr");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = .{ .tx_fsk = .{ .bitrate = 1, .fdev = 0 } }, .data = "a" }, "txpk.fdev");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = lora, .data = "" }, "txpk.size");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = lora, .data = &@as([256]u8, @splat('a')) }, "txpk.size");
    // Decoder: timing combinations and other errors.
    const body_fmt = "{{\"txpk\":{{{s}\"freq\":868.1,\"rfch\":0,\"modu\":\"LORA\",\"datr\":\"SF7BW125\",\"codr\":\"4/5\",\"size\":1,\"data\":\"QQ==\"}}}}";
    try testing.expectEqualDeep(J.TxTiming{ .tmst = 5 }, (try okOf(J.Txpk, try J.decodePullResp(a, try std.fmt.allocPrint(a, body_fmt, .{"\"imme\":false,\"tmst\":5,"})))).timing);
    _ = try okOf(J.Txpk, try J.decodePullResp(a, try std.fmt.allocPrint(a, body_fmt, .{"\"brd\":0,\"ant\":0,\"imme\":true,"})));
    for ([_][]const u8{ "", "\"imme\":false,", "\"imme\":true,\"tmst\":1,", "\"tmst\":1,\"tmms\":2,", "\"imme\":true,\"tmms\":2,", "\"imme\":true,\"tmst\":1,\"tmms\":2," }) |timing|
        try expect(a, .pull_resp, try std.fmt.allocPrint(a, body_fmt, .{timing}), .{ .invalid = "txpk" });
    try expect(a, .pull_resp, try std.fmt.allocPrint(a, body_fmt, .{"\"imme\":1,"}), .{ .wrong = "txpk.imme" });
    try expect(a, .pull_resp, "{}", .{ .missing = "txpk" });
    try expect(a, .pull_resp, "{\"txpk\":[]}", .{ .wrong = "txpk" });
    const se = (try decodeErr(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","codr":"4/5","size":2,"data":"QQ=="}}
    )).?;
    try testing.expectEqualStrings("txpk.size", se.size_mismatch.field);
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","codr":"4/5","data":"QQ=="}}
    , .{ .missing = "txpk.size" });
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"FSK","datr":50000,"size":1,"data":"QQ=="}}
    , .{ .missing = "txpk.fdev" });
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","size":1,"data":"QQ=="}}
    , .{ .missing = "txpk.codr" });
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","codr":"4/5","size":1,"data":"Q!=="}}
    , .{ .bad_base64 = "txpk.data" });
}

test "gwmp json tx ack" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    const values = [_]struct { []const u8, J.TxAck }{
        .{ "NONE", .no_error },                 .{ "TOO_LATE", .too_late },                 .{ "TOO_EARLY", .too_early },
        .{ "COLLISION_PACKET", .collision_packet }, .{ "COLLISION_BEACON", .collision_beacon }, .{ "TX_FREQ", .tx_freq },
        .{ "TX_POWER", .tx_power },             .{ "GPS_UNLOCKED", .gps_unlocked },         .{ "SOMETHING_NEW", .{ .other = "SOMETHING_NEW" } },
    };
    for (values) |v| {
        const json = try std.fmt.allocPrint(a, "{{\"txpk_ack\":{{\"error\":\"{s}\"}}}}", .{v[0]});
        try testing.expect((try okOf(J.TxAck, try J.decodeTxAck(a, json))).eql(v[1]));
        try testing.expectEqualStrings(v[0], v[1].toString());
        try testing.expect(J.TxAck.ofString(v[0]).eql(v[1]));
    }
    try testing.expect((try okOf(J.TxAck, try J.decodeTxAck(a, ""))) == .no_error);
    try testing.expect((try okOf(J.TxAck, try J.decodeTxAck(a, "{\"txpk_ack\":{}}"))) == .no_error);
    try testing.expect((try okOf(J.TxAck, try J.decodeTxAck(a, "{\"txpk_ack\":{\"warn\":\"TX_POWER\",\"value\":20}}"))) == .no_error);
    try expect(a, .tx_ack, "{}", .{ .missing = "txpk_ack" });
    try expect(a, .tx_ack, "{\"txpk_ack\":\"NONE\"}", .{ .wrong = "txpk_ack" });
    try expect(a, .tx_ack, "{\"txpk_ack\":{\"error\":1}}", .{ .wrong = "txpk_ack.error" });
    try expect(a, .tx_ack, " ", .invalid_json);
}

/// Decoding must return (ok or a typed error), never fail otherwise; the
/// testing allocator catches leaks and the arena is reset per input.
fn neverRaises(s: []const u8) !void {
    var arena = Arena.init();
    defer arena.deinit();
    _ = try J.decodePushData(arena.a(), s);
    _ = try J.decodePullResp(arena.a(), s);
    _ = try J.decodeTxAck(arena.a(), s);
}

test "gwmp json robustness" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    const t = try okOf(J.Txpk, try J.txpk(a, .{ .timing = .{ .tmst = 7 }, .freq = 868.1, .rfch = 0, .modulation = lora, .data = "abc" }));
    const samples = [_][]const u8{ try loraWithStat(a), fsk_rxpk, stat_only, try rx(a, &.{}), try J.encodePullResp(a, t), "{\"txpk_ack\":{\"error\":\"TOO_LATE\"}}" };
    for (samples) |s| for (0..s.len + 1) |n| try neverRaises(s[0..n]);
    var prng: std.Random.DefaultPrng = .init(0x6a50_2026);
    const r = prng.random();
    const alphabet = "{}[]\":,0123456789.-+eEtruefalsnl rxpkdatsizeQ=/\\";
    var buf: [64]u8 = undefined;
    for (0..20_000) |_| {
        const n = r.uintLessThan(usize, 64);
        for (buf[0..n]) |*c| c.* = if (r.boolean()) r.int(u8) else alphabet[r.uintLessThan(usize, alphabet.len)];
        try neverRaises(buf[0..n]);
    }
    // Byte flips in valid samples.
    for (samples) |s| {
        const b = try a.dupe(u8, s);
        for (0..2_000) |_| {
            @memcpy(b, s);
            for (0..1 + r.uintLessThan(usize, 3)) |_| b[r.uintLessThan(usize, b.len)] = r.int(u8);
            try neverRaises(b);
        }
    }
    // Deep nesting stays within the size bound and does not fail.
    const depth = Gwmp.max_json_bytes / 2 - 1;
    try neverRaises(&(@as([depth]u8, @splat('[')) ++ @as([depth]u8, @splat(']'))));
    try neverRaises(&@as([Gwmp.max_json_bytes]u8, @splat('[')));
}

// PORT STATUS
// source: test/lorawan/gwmp_json_test.ml
// status: complete
// divergences: random corpora use `std.Random.DefaultPrng` (seed
//   0x6a502026) instead of OCaml's `Random.State.make [|0x6a50; 2026|]`;
//   "never raises" means every decoder returns ok or a typed error with no
//   leak.
