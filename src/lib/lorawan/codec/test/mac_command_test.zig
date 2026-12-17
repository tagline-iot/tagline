//! Port of test/lorawan_codec/mac_command_test.ml.

const std = @import("std");
const equal = @import("../../../compat/equal.zig").eql;
const M = @import("../../codec.zig").MacCommand;

fn Vector(comptime T: type) type {
    return struct { label: []const u8, bytes: []const u8, command: T };
}

fn of(comptime T: type, value: i64) T {
    return M.ofInt(T, value).?;
}

// Golden bytes derived from the LoRa Alliance TS001-1.0.4 specification,
// section 1.1 (little endian), Table 14 (CIDs), and the sections shown below.
const uplinks = [_]Vector(M.Uplink){
    .{ .label = "§5.1 LinkCheckReq", .bytes = "\x02", .command = .link_check_req },
    .{ .label = "§5.2 LinkADRAns", .bytes = "\x03\x05", .command = .{ .link_adr_ans = .{ .channel_mask_ack = true, .data_rate_ack = false, .power_ack = true } } },
    .{ .label = "§5.3 DutyCycleAns", .bytes = "\x04", .command = .duty_cycle_ans },
    .{ .label = "§5.4 RXParamSetupAns", .bytes = "\x05\x02", .command = .{ .rx_param_setup_ans = .{ .channel_ack = false, .rx2_data_rate_ack = true, .rx1_dr_offset_ack = false } } },
    .{ .label = "§5.5 DevStatusAns", .bytes = "\x06\xa7\x3b", .command = .{ .dev_status_ans = .{ .battery = 0xa7, .snr = -5 } } },
    .{ .label = "§5.6 NewChannelAns", .bytes = "\x07\x02", .command = .{ .new_channel_ans = .{ .frequency_ok = false, .data_rate_range_ok = true } } },
    .{ .label = "§5.7 RXTimingSetupAns", .bytes = "\x08", .command = .rx_timing_setup_ans },
    .{ .label = "§5.8 TXParamSetupAns", .bytes = "\x09", .command = .tx_param_setup_ans },
    .{ .label = "§5.6 DlChannelAns", .bytes = "\x0a\x01", .command = .{ .dl_channel_ans = .{ .frequency_ok = true, .uplink_frequency_exists = false } } },
    .{ .label = "§5.9 DeviceTimeReq", .bytes = "\x0d", .command = .device_time_req },
    .{ .label = "§12.1 PingSlotInfoReq", .bytes = "\x10\x07", .command = .{ .ping_slot_info_req = .{ .periodicity = 7 } } },
    .{ .label = "§12.3 PingSlotChannelAns", .bytes = "\x11\x02", .command = .{ .ping_slot_channel_ans = .{ .data_rate_ok = true, .channel_frequency_ok = false } } },
    .{ .label = "§12.2 BeaconFreqAns", .bytes = "\x13\x01", .command = .{ .beacon_freq_ans = .{ .beacon_frequency_ok = true } } },
};

const downlinks = [_]Vector(M.Downlink){
    .{ .label = "§5.1 LinkCheckAns", .bytes = "\x02\x14\x03", .command = .{ .link_check_ans = .{ .margin = 20, .gateway_count = 3 } } },
    .{ .label = "§5.2 LinkADRReq", .bytes = "\x03\x52\x34\x12\x36", .command = .{ .link_adr_req = .{ .data_rate = 5, .tx_power = 2, .channel_mask = 0x1234, .channel_mask_control = 3, .nb_trans = 6 } } },
    .{ .label = "§5.3 DutyCycleReq", .bytes = "\x04\x0f", .command = .{ .duty_cycle_req = .{ .max_duty_cycle = 15 } } },
    .{ .label = "§5.4 RXParamSetupReq", .bytes = "\x05\x25\x28\x76\x84", .command = .{ .rx_param_setup_req = .{ .rx1_dr_offset = 2, .rx2_data_rate = 5, .frequency = 8_681_000 } } },
    .{ .label = "§5.5 DevStatusReq", .bytes = "\x06", .command = .dev_status_req },
    .{ .label = "§5.6 NewChannelReq", .bytes = "\x07\x07\x00\x00\x00\x51", .command = .{ .new_channel_req = .{ .channel_index = 7, .frequency = 0, .min_data_rate = 1, .max_data_rate = 5 } } },
    .{ .label = "§5.7 RXTimingSetupReq", .bytes = "\x08\x00", .command = .{ .rx_timing_setup_req = .{ .delay = 0 } } },
    .{ .label = "§5.8 TXParamSetupReq", .bytes = "\x09\x2b", .command = .{ .tx_param_setup_req = .{ .downlink_dwell_time = .ms_400, .uplink_dwell_time = .no_limit, .max_eirp = 11 } } },
    .{ .label = "§5.6 DlChannelReq", .bytes = "\x0a\x08\x28\x76\x84", .command = .{ .dl_channel_req = .{ .channel_index = 8, .frequency = 8_681_000 } } },
    .{ .label = "§5.9 DeviceTimeAns", .bytes = "\x0d\x78\x56\x34\xf2\x80", .command = .{ .device_time_ans = .{ .gps_seconds = 0xf2345678, .fractional_seconds = 128 } } },
    .{ .label = "§12.1 PingSlotInfoAns", .bytes = "\x10", .command = .ping_slot_info_ans },
    .{ .label = "§12.3 PingSlotChannelReq", .bytes = "\x11\x28\x76\x84\x05", .command = .{ .ping_slot_channel_req = .{ .frequency = 8_681_000, .data_rate = 5 } } },
    .{ .label = "§12.2 BeaconFreqReq", .bytes = "\x13\x28\x76\x84", .command = .{ .beacon_freq_req = .{ .frequency = 8_681_000 } } },
};

const DownResult = @import("../../../result.zig").Result(M.CommandList(M.Downlink), M.Error);
const UpResult = @import("../../../result.zig").Result(M.Decoded(M.Uplink), M.TooLarge);

fn downOk(commands: []const M.Downlink) DownResult {
    return .{ .ok = M.CommandList(M.Downlink).fromSlice(commands) };
}

fn complete(commands: []const M.Uplink) UpResult {
    return .{ .ok = .{ .commands = M.CommandList(M.Uplink).fromSlice(commands), .status = .complete } };
}

fn stopped(commands: []const M.Uplink, offset: usize, reason: M.StopReason) UpResult {
    return .{ .ok = .{ .commands = M.CommandList(M.Uplink).fromSlice(commands), .status = .{ .stopped = .{ .reason = reason, .offset = offset } } } };
}

fn check(label: []const u8, ok: bool) !void {
    if (!ok) {
        std.debug.print("check failed: {s}\n", .{label});
        return error.TestUnexpectedResult;
    }
}

const Concat = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,
    fn add(self: *Concat, bytes: []const u8) void {
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    fn slice(self: *const Concat) []const u8 {
        return self.buf[0..self.len];
    }
};

test "test_downlink" {
    var before: Concat = .{};
    var commands: [downlinks.len]M.Downlink = undefined;
    var out: [600]u8 = undefined;
    for (downlinks, 0..) |v, n| {
        try check(v.label, equal(M.decodeDownlink(v.bytes), downOk(&.{v.command})));
        try check(v.label, std.mem.eql(u8, M.encodeDownlink(&.{v.command}, &out), v.bytes));
        try check(v.label, equal(M.decodeDownlink(M.encodeDownlink(&.{v.command}, &out)), downOk(&.{v.command})));
        const offset = before.len;
        const cid = v.bytes[0];
        const needed = v.bytes.len;
        // A cut at a command boundary is itself a valid shorter sequence.
        try check(v.label, equal(M.decodeDownlink(before.slice()), downOk(commands[0..n])));
        for (1..needed) |available| {
            var cut = before;
            cut.add(v.bytes[0..available]);
            try check(v.label, equal(M.decodeDownlink(cut.slice()), .{ .err = .{ .truncated = .{ .offset = offset, .cid = cid, .needed = needed, .available = available } } }));
        }
        for ([_]u8{ 0x01, 0x0b, 0x0c, 0x0e, 0x0f, 0xff }) |unknown| {
            var bad = before;
            bad.add(&.{unknown});
            bad.add(v.bytes);
            try check(v.label, equal(M.decodeDownlink(bad.slice()), .{ .err = .{ .unknown_cid = .{ .offset = offset, .cid = unknown } } }));
        }
        before.add(v.bytes);
        commands[n] = v.command;
    }
    try check("multi-command decode", equal(M.decodeDownlink(before.slice()), downOk(&commands)));
    try check("multi-command encode", std.mem.eql(u8, M.encodeDownlink(&commands, &out), before.slice()));
    const ff: [256]u8 = @splat(0xff);
    try check("oversize takes precedence", equal(M.decodeDownlink(&ff), .{ .err = .{ .too_large = .{ .length = 256 } } }));
}

test "test_uplink" {
    var before: Concat = .{};
    var commands: [uplinks.len]M.Uplink = undefined;
    var out: [600]u8 = undefined;
    for (uplinks, 0..) |v, n| {
        try check(v.label, equal(M.decodeUplink(v.bytes), complete(&.{v.command})));
        try check(v.label, std.mem.eql(u8, M.encodeUplink(&.{v.command}, &out), v.bytes));
        const offset = before.len;
        const needed = v.bytes.len;
        const cid = v.bytes[0];
        try check(v.label, equal(M.decodeUplink(before.slice()), complete(commands[0..n])));
        for (1..needed) |available| {
            var cut = before;
            cut.add(v.bytes[0..available]);
            try check(v.label, equal(M.decodeUplink(cut.slice()), stopped(commands[0..n], offset, .{ .truncated_command = .{ .cid = cid, .needed = needed, .available = available } })));
        }
        before.add(v.bytes);
        commands[n] = v.command;
    }
    try check("complete sequence", equal(M.decodeUplink(before.slice()), complete(&commands)));
    try check("known, unknown, known", equal(M.decodeUplink("\x02\x42\x0d"), stopped(&.{.link_check_req}, 1, .{ .unknown_cid = 0x42 })));
    try check("unknown, known", equal(M.decodeUplink("\x42\x0d"), stopped(&.{}, 0, .{ .unknown_cid = 0x42 })));
    try check("known, known", equal(M.decodeUplink("\x0d\x10\xff"), complete(&.{ .device_time_req, .{ .ping_slot_info_req = .{ .periodicity = 7 } } })));
    try check("known, proprietary", equal(M.decodeUplink("\x02\x80\x0d"), stopped(&.{.link_check_req}, 1, .{ .proprietary_cid = 0x80 })));
    try check("known, truncated", equal(M.decodeUplink("\x02\x10"), stopped(&.{.link_check_req}, 1, .{ .truncated_command = .{ .cid = 0x10, .needed = 2, .available = 1 } })));
    try check("§12.4 deprecated BeaconTimingReq", equal(M.decodeUplink("\x12\x0d"), complete(&.{ .beacon_timing_req, .device_time_req })));
    try check("deprecated command omitted on encode", M.encodeUplink(&.{.beacon_timing_req}, &out).len == 0);
    try check("deprecated downlink unsupported", equal(M.decodeDownlink("\x12"), .{ .err = .{ .unknown_cid = .{ .offset = 0, .cid = 0x12 } } }));
    const ff: [256]u8 = @splat(0xff);
    try check("oversize takes precedence", equal(M.decodeUplink(&ff), .{ .err = .{ .length = 256 } }));
}

test "test_rfu" {
    var out: [64]u8 = undefined;
    const up = M.decodeUplink("\x03\xfd\x05\xfa\x06\xff\xe0\x07\xfe\x0a\xfd\x10\xfd\x11\xfd\x13\xff").ok;
    try std.testing.expectEqualSlices(u8, "\x03\x05\x05\x02\x06\xff\x20\x07\x02\x0a\x01\x10\x05\x11\x01\x13\x01", M.encodeUplink(up.commands.items(), &out));
    const d1 = M.decodeDownlink("\x11\x28\x76\x84\xf5").ok;
    try std.testing.expectEqualSlices(u8, "\x11\x28\x76\x84\x05", M.encodeDownlink(d1.items(), &out));
    const d2 = M.decodeDownlink("\x03\xff\x00\xff\xf0\x04\xff\x05\xa5\xff\xff\xff\x08\xf1\x09\xd0").ok;
    try std.testing.expectEqualSlices(u8, "\x03\xff\x00\xff\x70\x04\x0f\x05\x25\xff\xff\xff\x08\x01\x09\x10", M.encodeDownlink(d2.items(), &out));
}

fn bounds(comptime T: type, low: i64, high: i64) !void {
    try std.testing.expect(M.ofInt(T, low - 1) == null);
    try std.testing.expect(M.ofInt(T, high + 1) == null);
    try std.testing.expect(M.ofInt(T, low) != null and M.ofInt(T, high) != null);
}

test "test_bounds" {
    try bounds(M.Uint8, 0, 255);
    try bounds(M.Nibble, 0, 15);
    try bounds(M.Uint3, 0, 7);
    try bounds(M.ChannelMask, 0, 65535);
    try bounds(M.Frequency, 0, 0xffffff);
    try bounds(M.Snr, -32, 31);
    const max: [M.max_input_bytes]u8 = @splat(0x02);
    const all: [M.max_input_bytes]M.Uplink = @splat(.link_check_req);
    try std.testing.expect(equal(M.decodeUplink(&max), complete(&all)));
    _ = of;
}

/// Appends up to 24 commands; records each command's end offset in `ends`.
fn generated(comptime T: type, rng: std.Random, pool: []const Vector(T), out: *Concat, ends: *[25]usize) usize {
    const count = rng.uintLessThan(usize, 25);
    for (0..count) |i| {
        const golden = pool[rng.uintLessThan(usize, pool.len)].bytes;
        out.add(golden[0..1]);
        for (1..golden.len) |_| out.add(&.{rng.int(u8)});
        ends[i] = out.len;
    }
    return count;
}

test "test_random" {
    // Property kept, generator differs from OCaml's Random (semantic-gotchas.md).
    const seed = 0x10402;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var out: [600]u8 = undefined;
    for (1..10_001) |iteration| {
        errdefer std.debug.print("seed=0x{x} iteration={d}\n", .{ seed, iteration });
        const length = rng.uintLessThan(usize, 270);
        var bytes: [270]u8 = undefined;
        rng.bytes(bytes[0..length]);

        var ends: [25]usize = undefined;
        var down: Concat = .{};
        _ = generated(M.Downlink, rng, &downlinks, &down, &ends);
        const down_commands = M.decodeDownlink(down.slice()).ok;
        try check("generated downlink round trip", equal(M.decodeDownlink(M.encodeDownlink(down_commands.items(), &out)), .{ .ok = down_commands }));

        var valid: Concat = .{};
        const pieces = generated(M.Uplink, rng, &uplinks, &valid, &ends);
        var each: M.CommandList(M.Uplink) = .{};
        var start: usize = 0;
        for (ends[0..pieces]) |end| {
            const alone = M.decodeUplink(valid.slice()[start..end]).ok;
            for (alone.commands.items()) |c| {
                each.buffer[each.len] = c;
                each.len += 1;
            }
            start = end;
        }
        try check("valid sequence preserves every command", equal(M.decodeUplink(valid.slice()), complete(each.items())));
        const up_commands = M.decodeUplink(valid.slice()).ok;
        try check("generated uplink round trip", equal(M.decodeUplink(M.encodeUplink(up_commands.commands.items(), &out)), complete(up_commands.commands.items())));
        var with_unknown = valid;
        with_unknown.add("\x42");
        with_unknown.add(bytes[0..@min(50, length)]);
        try check("unknown stops at generated prefix", equal(M.decodeUplink(with_unknown.slice()), stopped(up_commands.commands.items(), valid.len, .{ .unknown_cid = 0x42 })));

        switch (M.decodeUplink(bytes[0..length])) {
            .err => |e| try check("oversize length", e.length == length),
            .ok => |d| switch (d.status) {
                .complete => {
                    var deprecated: usize = 0;
                    for (d.commands.items()) |c| deprecated += @intFromBool(c == .beacon_timing_req);
                    try check("complete wire width", M.encodeUplink(d.commands.items(), &out).len == length - deprecated);
                },
                .stopped => |s| try check("prefix decodes completely", equal(M.decodeUplink(bytes[0..s.offset]), complete(d.commands.items()))),
            },
        }
    }
}
