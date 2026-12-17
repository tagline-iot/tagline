//! Port of test/gateway_core/gateway_core_test.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const yojson = @import("../../../compat/yojson.zig");
const Bs = @import("../../basic_station.zig");
const G = @import("../../gateway_core.zig");
const Station = G.Station;
const Gwmp = @import("../../gwmp/gwmp.zig");
const Json = @import("../../gwmp/gwmp_json.zig");
const Udp = @import("../../gwmp/udp_uplink.zig");

fn stationUplink(a: Allocator, comptime body: []const u8, gps: i64) !Bs.Incoming {
    const raw = try std.fmt.allocPrint(a, "{{" ++ body ++ ",\"DR\":5,\"Freq\":868100000,\"upinfo\":{{\"rctx\":2,\"xtime\":9223372036854775807,\"gpstime\":{d},\"rssi\":-73,\"snr\":-1.25}}}}", .{gps});
    return (try Bs.decodeGatewayMessage(a, Bs.default_limits, raw)).ok;
}

const updf =
    \\ "msgtype":"updf","MHdr":64,"DevAddr":-2147483647,"FCtrl":129,"FCnt":65535,"FOpts":"02","FPort":42,"FRMPayload":"aBcD","MIC":-2147483648
;
const jreq =
    \\ "msgtype":"jreq","MHdr":4,"JoinEui":"00-0F-A1-23-00-F8-01-00","DevEui":"ff-01-02-03-04-05-06-07","DevNonce":4660,"MIC":-1
;

const gateway: G.GatewayId = 0xaa555a0000000101;
const lora: G.DataRate = .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125_000 } };
const fsk: G.DataRate = .{ .fsk = .{ .bitrate = 50_000 } };

const rates = blk: {
    var r: [16]Bs.DataRate = @splat(.unavailable);
    r[5] = .{ .lora = .{ .spreading_factor = 7, .bandwidth_khz = 125, .downlink_only = false } };
    r[7] = .{ .fsk = .{ .downlink_only = true } };
    break :blk r;
};

test "gateway core station to uplink" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const up = (try Station.toUplink(a, null, gateway, &rates, try stationUplink(a, updf, 0))).ok;
    try testing.expectEqual(gateway, up.gateway);
    try testing.expectEqualSlices(u8, "\x40\x01\x00\x00\x80\x81\xff\xff\x02\x2a\xab\xcd\x00\x00\x00\x80", up.phy_payload);
    try testing.expect(up.frequency_hz == 868_100_000 and up.data_rate.eql(lora));
    try testing.expect(up.rssi_dbm.? == -73 and up.snr_db.? == -1.25);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), up.counter.?.xtime.xtime);
    try testing.expectEqual(@as(i64, 2), up.counter.?.xtime.rctx);
    try testing.expect(up.gps_time_us == null);
    const join = try stationUplink(a, jreq, 123_000_001);
    const jup = (try Station.toUplink(a, null, gateway, &rates, join)).ok;
    // LoRaWAN L2 1.0.4 Join-request layout, including the original MHDR.
    try testing.expectEqualSlices(u8, "\x04\x00\x01\xf8\x00\x23\xa1\x0f\x00\x07\x06\x05\x04\x03\x02\x01\xff\x34\x12\xff\xff\xff\xff", jup.phy_payload);
    try testing.expectEqual(@as(?i64, 123_000_001), jup.gps_time_us);
    try testing.expect((try Station.toUplink(a, null, gateway, &rates, .{ .timesync_request = .{ .txtime = 0 } })).err == .unsupported_message);
    const fsk_rates: [6]Bs.DataRate = @splat(.{ .fsk = .{ .downlink_only = false } });
    try testing.expect((try Station.toUplink(a, 50_000, gateway, &fsk_rates, join)).ok.data_rate.eql(fsk));
    const downlink_rates: [6]Bs.DataRate = @splat(.{ .fsk = .{ .downlink_only = true } });
    try testing.expectEqual(@as(i64, 5), (try Station.toUplink(a, 50_000, gateway, &downlink_rates, join)).err.unsupported_uplink_rate);
    // MHdr 256 and DevNonce 65536 are unrepresentable (u8/u16); a reserved
    // MHdr bit is still rejected.
    var bad = join.jreq;
    bad.mhdr = 0x20;
    try testing.expectEqualStrings("MHdr", (try Station.toUplink(a, null, gateway, &rates, .{ .jreq = bad })).err.invalid_uplink_field);
}

const downlink: G.Downlink = .{
    .gateway = gateway,
    .phy_payload = "\x60\x00\xff",
    .frequency_hz = 868_100_000,
    .data_rate = lora,
    .timing = .immediate,
};

fn convert(a: Allocator, class_a: ?Station.ClassA, rctx: ?i64, d: G.Downlink) !@import("../../../result.zig").Result(Bs.Dnmsg, Station.Error) {
    return Station.toDnmsg(a, .{ .fsk_bitrate = 50_000, .class_a = class_a, .rctx = rctx, .data_rates = &rates, .dev_eui = 0xff01020304050607, .diid = std.math.maxInt(i64), .priority = 255 }, d);
}

fn compare(a: Allocator, comptime body: []const u8, dnmsg: Bs.Dnmsg) !void {
    const common =
        \\"msgtype":"dnmsg","DevEui":"FF-01-02-03-04-05-06-07","diid":9223372036854775807,"pdu":"6000FF","priority":255,
    ;
    const expected = try yojson.fromString(a, "{" ++ common ++ body ++ "}");
    const actual = try yojson.fromString(a, try Bs.encodeServerMessage(a, .{ .dnmsg = dnmsg }));
    try testing.expectEqual(expected.assoc.len, actual.assoc.len);
    for (expected.assoc) |m| {
        const v = actual.member(m.key) orelse return error.TestUnexpectedResult;
        try testing.expect(std.meta.activeTag(v) == std.meta.activeTag(m.value));
        switch (v) {
            .int => |n| try testing.expectEqual(m.value.int, n),
            .string => |s| try testing.expectEqualStrings(m.value.string, s),
            .intlit => |s| try testing.expectEqualStrings(m.value.intlit, s),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "gateway core station to dnmsg" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try compare(a, "\"dC\":2,\"RX2DR\":5,\"RX2Freq\":868100000", (try convert(a, null, null, downlink)).ok);
    var gps = downlink;
    gps.timing = .{ .gps = 1_234_567 };
    gps.data_rate = fsk;
    try compare(a, "\"dC\":1,\"DR\":7,\"Freq\":868100000,\"gpstime\":1234567,\"rctx\":0", (try convert(a, null, 0, gps)).ok);
    var reply = downlink;
    reply.timing = .{ .concentrator = .{ .xtime = .{ .xtime = 12, .rctx = 2 } } };
    try compare(a, "\"dC\":0,\"RxDelay\":1,\"RX1DR\":5,\"RX1Freq\":868100000,\"xtime\":12,\"rctx\":2", (try convert(a, .{ .window = .rx1, .rx_delay = 1 }, null, reply)).ok);
    try compare(a, "\"dC\":0,\"RxDelay\":1,\"RX2DR\":5,\"RX2Freq\":868100000,\"xtime\":12,\"rctx\":2", (try convert(a, .{ .window = .rx2, .rx_delay = 1 }, null, reply)).ok);
    try testing.expect((try convert(a, null, null, reply)).err == .missing_class_a_window);
    var tmst = downlink;
    tmst.timing = .{ .concentrator = .{ .tmst = .{ .counter_us = 123, .rx_rf_chain = null } } };
    try testing.expect((try convert(a, null, null, tmst)).err == .unsupported_counter);
    var odd = downlink;
    odd.data_rate = .{ .fsk = .{ .bitrate = 125_000 } };
    try testing.expect((try convert(a, null, null, odd)).err.unsupported_downlink_rate.eql(odd.data_rate));
    var zero = downlink;
    zero.frequency_hz = 0;
    const e = (try convert(a, null, null, zero)).err;
    try testing.expect(e == .invalid_station_message and e.invalid_station_message == .invalid_value);
}

// Adapted from test/lorawan/gwmp_json_test.ml and Semtech PROTOCOL.TXT.
fn packet(a: Allocator, wire: []const u8) !Json.Rxpk {
    const p = (try Json.decodePushData(a, wire)).ok;
    try testing.expectEqual(1, p.rxpk.len);
    return p.rxpk[0];
}

test "gateway core udp to uplink" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gateway_eui = Gwmp.GatewayEui.ofHex("aa555a0000000101").?;
    var rx = try packet(a,
        \\{"rxpk":[{"tmst":3512348611,"chan":2,"rfch":0,
        \\"freq":866.349812,"stat":1,"modu":"LORA","datr":"SF7BW125","codr":"4/6",
        \\"rssi":-35,"lsnr":5.1,"size":1,"data":"AA=="}]}
    );
    var up = Udp.toUplink(gateway_eui, rx).ok;
    try testing.expect(up.gateway == gateway and std.mem.eql(u8, up.phy_payload, "\x00"));
    try testing.expect(up.frequency_hz == 866_349_812 and up.data_rate.eql(lora));
    try testing.expect(up.rssi_dbm.? == -35 and up.snr_db.? == 5.1);
    try testing.expectEqual(@as(i64, 3_512_348_611), up.counter.?.tmst.counter_us);
    try testing.expectEqual(@as(?i64, 0), up.counter.?.tmst.rx_rf_chain);
    try testing.expect(up.gps_time_us == null);
    var bad = rx;
    bad.stat = .crc_bad;
    try testing.expect(Udp.toUplink(gateway_eui, bad).err == .crc_failed);
    bad = rx;
    bad.freq = std.math.inf(f64);
    try testing.expectEqualStrings("freq", Udp.toUplink(gateway_eui, bad).err.invalid_uplink_field);
    bad = rx;
    bad.tmms = yojson.max_int;
    try testing.expectEqualStrings("tmms", Udp.toUplink(gateway_eui, bad).err.invalid_uplink_field);
    rx = try packet(a,
        \\{"rxpk":[{"time":"2013-03-31T16:21:17.530974Z",
        \\"tmms":1048176095000,"tmst":3512348514,"chan":9,"rfch":1,"freq":869.1,
        \\"stat":0,"modu":"FSK","datr":50000,"rssi":-75,"size":16,"data":"VEVTVF9QQUNLRVRfMTIzNA=="}]}
    );
    up = Udp.toUplink(gateway_eui, rx).ok;
    try testing.expect(std.mem.eql(u8, up.phy_payload, "TEST_PACKET_1234") and up.data_rate.eql(fsk));
    try testing.expect(up.snr_db == null and up.gps_time_us.? == 1_048_176_095_000_000);
}

test "gateway core udp to txpk" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Udp.TxpkOptions = .{ .rfch = 1, .coding_rate = .cr4_5 };
    var o = base;
    o.ipol = true;
    const immediate = (try Udp.toTxpk(a, o, downlink)).ok;
    try testing.expect(immediate.timing == .immediate and immediate.ipol.? == true);
    try testing.expect(immediate.powe == null and immediate.prea == null and immediate.ncrc == null);
    try testing.expect(immediate.freq == 868.1 and immediate.rfch == 1 and std.mem.eql(u8, immediate.data, downlink.phy_payload));
    try testing.expectEqualDeep(Json.TxModulation{ .tx_lora = .{ .data_rate = .{ .spreading_factor = .sf7, .bandwidth = .bw125 }, .coding_rate = .cr4_5 } }, immediate.modulation);
    var d = downlink;
    d.timing = .{ .concentrator = .{ .tmst = .{ .counter_us = 0xffffffff, .rx_rf_chain = 0 } } };
    const scheduled = (try Udp.toTxpk(a, base, d)).ok;
    try testing.expectEqualDeep(Json.TxTiming{ .tmst = 0xffffffff }, scheduled.timing);
    var gps_downlink = downlink;
    gps_downlink.data_rate = fsk;
    gps_downlink.timing = .{ .gps = 1_234_000 };
    const gps = (try Udp.toTxpk(a, .{ .rfch = 0, .fdev = 25_000 }, gps_downlink)).ok;
    try testing.expectEqualDeep(Json.TxTiming{ .tmms = 1234 }, gps.timing);
    try testing.expectEqualDeep(Json.TxModulation{ .tx_fsk = .{ .bitrate = 50_000, .fdev = 25_000 } }, gps.modulation);
    for ([_]Json.Txpk{ immediate, scheduled, gps }) |p|
        try testing.expect((try Json.decodePullResp(a, try Json.encodePullResp(a, p))).ok.eql(p));
    d = downlink;
    d.timing = .{ .gps = 1234 };
    try testing.expectEqual(@as(i64, 1234), (try Udp.toTxpk(a, base, d)).err.gps_time_not_representable);
    d.timing = .{ .concentrator = .{ .xtime = .{ .xtime = 12, .rctx = 2 } } };
    try testing.expect((try Udp.toTxpk(a, base, d)).err == .unsupported_counter);
    try testing.expect((try Udp.toTxpk(a, .{ .rfch = 0 }, downlink)).err == .missing_lora_coding_rate);
    try testing.expect((try Udp.toTxpk(a, .{ .rfch = 0 }, gps_downlink)).err == .missing_fsk_deviation);
    d = downlink;
    d.data_rate = .{ .lora = .{ .spreading_factor = 8, .bandwidth_hz = 125_001 } };
    try testing.expect((try Udp.toTxpk(a, base, d)).err.unsupported_lora_rate.eql(d.data_rate));
    d = downlink;
    d.phy_payload = "";
    const e = (try Udp.toTxpk(a, base, d)).err;
    try testing.expectEqualStrings("txpk.size", e.invalid_txpk.invalid_value.field);
}

// PORT STATUS
// source: test/gateway_core/gateway_core_test.ml
// status: complete
// divergences: MHdr 256 / DevNonce 65536 cases are type-level (u8/u16);
//   a reserved MHdr bit case replaces the first.
