//! Port of test/lns_domain/downlink_test.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const gateway_core = @import("../../../../lib/lorawan/gateway_core.zig");
const Rx1Plan = domain.Rx1Plan;
const DownlinkQueue = domain.DownlinkQueue;
const Attempt = domain.Attempt;

const Options = struct {
    frequency_hz: i64 = 868_100_000,
    dr: i64 = 0,
    counter: ?gateway_core.Counter = .{ .tmst = .{ .counter_us = 42, .rx_rf_chain = null } },
};

fn reception(options: Options) gateway_core.Uplink {
    return .{
        .gateway = 0,
        .phy_payload = "",
        .frequency_hz = options.frequency_hz,
        .data_rate = .{ .lora = .{ .spreading_factor = 12 - options.dr, .bandwidth_hz = 125_000 } },
        .rssi_dbm = null,
        .snr_db = null,
        .counter = options.counter,
        .gps_time_us = null,
    };
}

fn withTmst(counter_us: i64) gateway_core.Uplink {
    return reception(.{ .counter = .{ .tmst = .{ .counter_us = counter_us, .rx_rf_chain = null } } });
}

test "downlink rx1" {
    for ([_]i64{ 868_100_000, 868_300_000, 868_500_000 }) |frequency_hz| {
        for (0..6) |dr| {
            const uplink = reception(.{ .frequency_hz = frequency_hz, .dr = @intCast(dr) });
            const Case = struct { Rx1Plan.Kind, i64 };
            for ([_]Case{ .{ .data, 1_000_000 }, .{ .join_accept, 5_000_000 } }) |case| {
                const kind, const delay_us = case;
                const result = try Rx1Plan.plan(kind, uplink);
                try testing.expectEqual(Rx1Plan.Timing{ .tmst = 42 + delay_us }, result.timing);
                try testing.expectEqual(delay_us * 1_000, result.delay_ns);
                try testing.expectEqual(frequency_hz, result.frequency_hz);
                try testing.expect(result.data_rate.eql(uplink.data_rate));
            }
        }
    }
    const wrapped = try Rx1Plan.plan(.data, withTmst(0xffff_ffff));
    try testing.expectEqual(Rx1Plan.Timing{ .tmst = 999_999 }, wrapped.timing);
    const wrapped_join = try Rx1Plan.plan(.join_accept, withTmst(0xffff_ffff));
    try testing.expectEqual(Rx1Plan.Timing{ .tmst = 4_999_999 }, wrapped_join.timing);
    try testing.expectError(error.InvalidTmst, Rx1Plan.plan(.data, withTmst(-1)));
    try testing.expectError(error.InvalidTmst, Rx1Plan.plan(.data, withTmst(0x1_0000_0000)));
    try testing.expectError(error.MissingCounter, Rx1Plan.plan(.data, reception(.{ .counter = null })));
    var gps_only = reception(.{ .counter = null });
    gps_only.gps_time_us = 100;
    try testing.expectError(error.MissingCounter, Rx1Plan.plan(.join_accept, gps_only));
    try testing.expectError(error.UnsupportedFrequency, Rx1Plan.plan(.data, reception(.{ .frequency_hz = 867_100_000 })));
    const uplink = reception(.{});
    var dr6 = uplink;
    dr6.data_rate = .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 250_000 } };
    try testing.expectError(error.UnsupportedDataRate, Rx1Plan.plan(.data, dr6));
    var fsk = uplink;
    fsk.data_rate = .{ .fsk = .{ .bitrate = 50_000 } };
    try testing.expectError(error.UnsupportedDataRate, Rx1Plan.plan(.data, fsk));

    const Boundary = struct { Rx1Plan.Kind, i64 };
    for ([_]Boundary{ .{ .data, 900_000_100 }, .{ .join_accept, 4_900_000_100 } }) |case| {
        const kind, const boundary = case;
        const result = try Rx1Plan.plan(kind, uplink);
        const received_mono: i64 = 100;
        try testing.expectEqual(.feasible, result.feasible(null, boundary - 1, received_mono));
        try testing.expectEqual(.feasible, result.feasible(null, boundary, received_mono));
        try testing.expectEqual(.missed_window, result.feasible(null, boundary + 1, received_mono));
    }
    const result = try Rx1Plan.plan(.data, uplink);
    try testing.expectEqual(.feasible, result.feasible(1_000_000_000, 0, 0));
    try testing.expectEqual(.missed_window, result.feasible(1_000_000_001, 0, 0));
    try testing.expectEqual(.missed_window, result.feasible(-1, 0, 0));
    try testing.expectEqual(.feasible, result.feasible(0, 1_000_000_000, 0));
    try testing.expectEqual(.missed_window, result.feasible(0, -1, 0));
    try testing.expectEqual(.missed_window, result.feasible(null, std.math.maxInt(i64), std.math.minInt(i64)));
}

test "downlink station rx1" {
    const Case = struct { Rx1Plan.Kind, i64, i64 };
    const cases = [_]Case{ .{ .data, 1, 1_000_000_000 }, .{ .join_accept, 5, 5_000_000_000 } };
    const uplink = struct {
        fn f(xtime: i64, rctx: i64) gateway_core.Uplink {
            return reception(.{ .frequency_hz = 868_300_000, .dr = 5, .counter = .{ .xtime = .{ .xtime = xtime, .rctx = rctx } } });
        }
    }.f;
    for (cases) |case| {
        const kind, const rx_delay_s, const delay_ns = case;
        const xtime = std.math.maxInt(i64);
        const rctx = std.math.minInt(i64);
        const result = try Rx1Plan.plan(kind, uplink(xtime, rctx));
        try testing.expectEqual(Rx1Plan.Timing{ .xtime = .{ .xtime = xtime, .rctx = rctx, .rx_delay_s = rx_delay_s } }, result.timing);
        try testing.expectEqual(@as(i64, 868_300_000), result.frequency_hz);
        try testing.expect(result.data_rate.eql(.{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125_000 } }));
        try testing.expectEqual(delay_ns, result.delay_ns);
        const received_mono: i64 = 100;
        const boundary = received_mono + (delay_ns - 100_000_000);
        try testing.expectEqual(.feasible, result.feasible(null, boundary, received_mono));
        try testing.expectEqual(.missed_window, result.feasible(null, boundary + 1, received_mono));
    }
    // Same seed as the OCaml test, but std.Random, not OCaml's generator.
    var prng: std.Random.DefaultPrng = .init(60411);
    const random = prng.random();
    for (0..1024) |_| {
        const xtime: i64 = @bitCast(random.int(u64));
        const rctx: i64 = @bitCast(random.int(u64));
        for (cases) |case| {
            const kind, const rx_delay_s, _ = case;
            const result = try Rx1Plan.plan(kind, uplink(xtime, rctx));
            try testing.expectEqual(Rx1Plan.Timing{ .xtime = .{ .xtime = xtime, .rctx = rctx, .rx_delay_s = rx_delay_s } }, result.timing);
        }
    }
}

test "downlink queue" {
    const queued = DownlinkQueue.queued;
    const claimed = try queued.transition(.claim);
    const scheduled = try claimed.transition(.{ .schedule = 0xffff_ffff });
    const sent = try scheduled.transition(.send);
    const events = [_]DownlinkQueue.Event{ .claim, .{ .schedule = 0xffff_ffff }, .send, .acknowledge, .fail, .expire, .cancel };
    const Legal = struct { DownlinkQueue.Event, DownlinkQueue.Status };
    const Row = struct { []const u8, DownlinkQueue, []const Legal };
    const rows = [_]Row{
        .{ "queued", queued, &.{ .{ .claim, .claimed }, .{ .expire, .expired }, .{ .cancel, .cancelled } } },
        .{ "claimed", claimed, &.{ .{ .{ .schedule = 0xffff_ffff }, .scheduled }, .{ .fail, .failed }, .{ .expire, .expired }, .{ .cancel, .cancelled } } },
        .{ "scheduled", scheduled, &.{ .{ .send, .sent }, .{ .fail, .failed }, .{ .expire, .expired }, .{ .cancel, .cancelled } } },
        .{ "sent", sent, &.{ .{ .acknowledge, .acknowledged }, .{ .fail, .failed }, .{ .expire, .expired }, .{ .cancel, .cancelled } } },
        .{ "acknowledged", try sent.transition(.acknowledge), &.{} },
        .{ "failed before commitment", try claimed.transition(.fail), &.{} },
        .{ "failed after commitment", try scheduled.transition(.fail), &.{} },
        .{ "expired before commitment", try queued.transition(.expire), &.{} },
        .{ "expired after commitment", try scheduled.transition(.expire), &.{} },
        .{ "cancelled before commitment", try queued.transition(.cancel), &.{} },
        .{ "cancelled after commitment", try scheduled.transition(.cancel), &.{} },
    };
    for (rows) |row| {
        _, const state, const legal = row;
        for (events) |event| {
            const expected: ?DownlinkQueue.Status = for (legal) |entry| {
                if (std.meta.eql(entry[0], event)) break entry[1];
            } else null;
            if (expected) |status| {
                const next = try state.transition(event);
                try testing.expectEqual(status, next.status);
                const counter: ?i64 = switch (event) {
                    .schedule => |value| value,
                    else => state.consumed_counter,
                };
                try testing.expectEqual(counter, next.consumed_counter);
            } else {
                try testing.expectError(error.IllegalTransition, state.transition(event));
            }
        }
    }
    try testing.expectEqual(@as(?i64, null), queued.consumed_counter);
    try testing.expectEqual(@as(?i64, 0), (try claimed.transition(.{ .schedule = 0 })).consumed_counter);
    try testing.expectError(error.InvalidCounter, claimed.transition(.{ .schedule = -1 }));
    try testing.expectError(error.InvalidCounter, claimed.transition(.{ .schedule = 0x1_0000_0000 }));
}

test "downlink attempt" {
    const submitted = try Attempt.transition(.planned, .submit);
    try testing.expect(submitted.eql(.submitted));
    const outcomes = [_]Attempt.Outcome{ .accepted, .{ .rejected = .too_late }, .timeout };
    const events = [_]Attempt.Event{ .submit, .{ .complete = outcomes[0] }, .{ .complete = outcomes[1] }, .{ .complete = outcomes[2] } };
    try testing.expectError(error.IllegalTransition, Attempt.transition(submitted, .submit));
    for (outcomes) |outcome| {
        const event: Attempt.Event = .{ .complete = outcome };
        try testing.expectError(error.IllegalTransition, Attempt.transition(.planned, event));
        const terminal = try Attempt.transition(submitted, event);
        try testing.expect(terminal.eql(.{ .finished = outcome }));
        for (events) |next| try testing.expectError(error.IllegalTransition, Attempt.transition(terminal, next));
    }
}

test "downlink tx ack" {
    const Case = struct { []const u8, Attempt.Outcome };
    for ([_]Case{
        .{ "NONE", .accepted },
        .{ "TOO_LATE", .{ .rejected = .too_late } },
        .{ "TOO_EARLY", .{ .rejected = .too_early } },
        .{ "COLLISION_PACKET", .{ .rejected = .collision_packet } },
        .{ "COLLISION_BEACON", .{ .rejected = .collision_beacon } },
        .{ "TX_FREQ", .{ .rejected = .tx_freq } },
        .{ "TX_POWER", .{ .rejected = .tx_power } },
        .{ "GPS_UNLOCKED", .{ .rejected = .gps_unlocked } },
        .{ "FUTURE_CODE", .{ .rejected = .{ .unknown = "FUTURE_CODE" } } },
        .{ "none", .{ .rejected = .{ .unknown = "none" } } },
        .{ "", .{ .rejected = .{ .unknown = "" } } },
    }) |case| {
        const code, const outcome = case;
        try testing.expect(domain.TxAck.ofString(code).eql(outcome));
    }
}
