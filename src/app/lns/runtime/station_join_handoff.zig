//! Build and queue a Station Class A JoinAccept after JoinService accepts a
//! Basic Station join request.

const std = @import("std");
const Allocator = std.mem.Allocator;
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");
const Station = @import("../station_server.zig");
const Domain = @import("../domain.zig");

pub const Request = struct {
    router: u64,
    dev_eui: u64,
    activation_id: Domain.ActivationId,
    payload: []const u8,
    rx1: Domain.Rx1Plan,
    handoff_deadline_mono_ms: i64,
};

/// Send a JoinAccept on the same live Station connection that supplied the
/// join request. Basic Station computes its transmit time from xtime/rctx and
/// RxDelay; the LNS selects the RX1 channel and data rate.
pub fn send(gpa: Allocator, service: *Station.Service, request: Request, now_mono_ms: i64) (Allocator.Error || Station.SendError || error{InvalidPlan})!void {
    const sender = service.sender(request.router) orelse return error.Offline;
    return sendVia(gpa, sender, request, now_mono_ms);
}

pub fn sendVia(gpa: Allocator, sender: Station.Service.Sender, request: Request, now_mono_ms: i64) (Allocator.Error || Station.SendError || error{InvalidPlan})!void {
    if (request.rx1.timing != .xtime) return error.InvalidPlan;
    if (now_mono_ms >= request.handoff_deadline_mono_ms) return error.TooLate;
    const radio_timing = request.rx1.timing.xtime;
    if (radio_timing.rx_delay_s != 5) return error.InvalidPlan;

    const diid = -request.activation_id.toInt64();
    const downlink: GatewayCore.Downlink = .{
        .gateway = request.router,
        .phy_payload = request.payload,
        .frequency_hz = request.rx1.frequency_hz,
        .data_rate = request.rx1.data_rate,
        .timing = .{ .concentrator = .{ .xtime = .{
            .xtime = radio_timing.xtime,
            .rctx = radio_timing.rctx,
        } } },
    };
    const encoded = switch (try GatewayCore.Station.toDnmsg(gpa, .{
        .data_rates = sender.dataRates(),
        .fsk_bitrate = 50_000,
        .dev_eui = request.dev_eui,
        .diid = diid,
        .priority = 0,
        .class_a = .{ .window = .rx1, .rx_delay = radio_timing.rx_delay_s },
    }, downlink)) {
        .ok => |message| message,
        .err => return error.InvalidPlan,
    };
    defer encoded.deinit(gpa);
    return sender.send(.{ .handoff_deadline_mono_ms = request.handoff_deadline_mono_ms }, .{
        .downlink = .{ .diid = diid, .message = encoded },
    });
}
