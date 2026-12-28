//! Semtech UDP gateway packet adapters used by the LNS gateway bridge.
//! Port of `bin/lns/gateway_route.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("compat").Result;
const Gwmp = @import("lorawan").gwmp;
const Json = @import("lorawan").gwmp_json;
const UdpUplink = @import("lorawan").udp_uplink;
const Core = @import("lorawan").gateway_core;
const Domain = @import("domain.zig");

pub fn gatewayId(eui: Gwmp.GatewayEui) i64 {
    return @bitCast(eui.toU64());
}

pub fn gatewayEui(id: i64) Gwmp.GatewayEui {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, @as(u64, @bitCast(id)), .big);
    return .{ .bytes = bytes };
}

pub const PushData = struct { uplinks: []const Core.Uplink, rejected: usize };

/// Decode every `rxpk`, preserving order and counting only invalid radio
/// records as rejected. A malformed JSON envelope is returned to the caller.
pub fn pushData(arena: Allocator, gateway: Gwmp.GatewayEui, json: []const u8) Allocator.Error!Result(PushData, Json.Error) {
    const body = switch (try Json.decodePushData(arena, json)) {
        .ok => |value| value,
        .err => |err| return .{ .err = err },
    };
    var uplinks: std.ArrayList(Core.Uplink) = .empty;
    var rejected: usize = 0;
    for (body.rxpk) |rx| switch (UdpUplink.toUplink(gateway, rx)) {
        .ok => |uplink| try uplinks.append(arena, uplink),
        .err => rejected += 1,
    };
    return .{ .ok = .{ .uplinks = try uplinks.toOwnedSlice(arena), .rejected = rejected } };
}

/// LoRaWAN downlinks always use coding rate 4/5; FSK has none.
pub fn txpk(arena: Allocator, downlink: Core.Downlink, power_dbm: i64) Allocator.Error!Result(Json.Txpk, UdpUplink.Error) {
    return UdpUplink.toTxpk(arena, .{
        .powe = power_dbm,
        .ipol = true,
        .coding_rate = switch (downlink.data_rate) {
            .lora => .cr4_5,
            .fsk => null,
        },
        .fdev = switch (downlink.data_rate) {
            .fsk => 25_000,
            .lora => null,
        },
        .rfch = 0,
    }, downlink);
}

pub fn txAckOutcome(arena: Allocator, json: []const u8) Allocator.Error!Result(Domain.Attempt.Outcome, Json.Error) {
    const decoded = try Json.decodeTxAck(arena, json);
    return switch (decoded) {
        .err => |err| .{ .err = err },
        .ok => |ack| .{ .ok = switch (ack) {
            .no_error => .accepted,
            else => Domain.TxAck.ofString(ack.toString()),
        } },
    };
}

pub const Target = union(enum) {
    data: struct { tenant: Domain.TenantId, attempt_id: i64 },
    join,
};

/// Bounded `(gateway, token)` routing table with oldest-first eviction and
/// expiry. Capacity defaults to the OCaml bridge's 4096 entries.
pub const Pending = struct {
    pub const capacity = 4096;
    pub const max_age_ns: i64 = 30_000_000_000;
    const Entry = struct { gateway: u64, token: Gwmp.Token, added: i64, target: Target, sequence: u64 };
    entries: [capacity]?Entry = @splat(null),
    next_sequence: u64 = 0,

    pub fn add(self: *Pending, now: i64, gateway: u64, token: Gwmp.Token, target: Target) void {
        var available: ?usize = null;
        var oldest: ?usize = null;
        for (&self.entries, 0..) |*slot, i| {
            if (slot.*) |entry| {
                if (entry.gateway == gateway and entry.token == token) {
                    available = i;
                    break;
                }
                if (oldest == null or entry.sequence < self.entries[oldest.?].?.sequence) oldest = i;
            } else if (available == null) available = i;
        }
        const index = available orelse oldest.?;
        self.entries[index] = .{ .gateway = gateway, .token = token, .added = now, .target = target, .sequence = self.next_sequence };
        self.next_sequence +%= 1;
    }

    pub fn take(self: *Pending, now: i64, gateway: u64, token: Gwmp.Token) ?Target {
        for (&self.entries) |*slot| if (slot.*) |entry| {
            if (entry.gateway == gateway and entry.token == token) {
                slot.* = null;
                if (now -% entry.added > max_age_ns) return null;
                return entry.target;
            }
        };
        return null;
    }
};

// PORT STATUS
// source: bin/lns/gateway_route.ml
// status: PUSH_DATA decoding, gateway IDs, TX_ACK translation and bounded
//         downlink token routing ported; exact diagnostic formatting pending.

// Data and join downlinks become PULL_RESP packets a gateway accepts.
const testing = std.testing;

fn expectEncoded(downlink: Core.Downlink, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const packet = switch (try txpk(arena.allocator(), downlink, 14)) {
        .ok => |value| value,
        .err => |err| {
            std.debug.print("downlink not encoded: {s}\n", .{@tagName(err)});
            return error.TestUnexpectedResult;
        },
    };
    const json = try Json.encodePullResp(arena.allocator(), packet);
    for (expected) |part| if (std.mem.indexOf(u8, json, part) == null) {
        std.debug.print("{s} is missing from {s}\n", .{ part, json });
        return error.TestUnexpectedResult;
    };
}

test "gateway route encodes LoRa downlinks with coding rate 4/5" {
    const lora: Core.DataRate = .{ .lora = .{ .spreading_factor = 10, .bandwidth_hz = 125_000 } };
    const timings = [_]struct { Core.Timing, []const u8 }{
        .{ .{ .concentrator = .{ .tmst = .{ .counter_us = 1_188_660_761, .rx_rf_chain = null } } }, "\"tmst\":1188660761" },
        .{ .immediate, "\"imme\":true" },
    };
    for (timings) |timing| try expectEncoded(
        .{ .gateway = 1, .phy_payload = "\x60\x01", .frequency_hz = 868_300_000, .data_rate = lora, .timing = timing[0] },
        &.{ "\"datr\":\"SF10BW125\"", "\"codr\":\"4/5\"", "\"ipol\":true", timing[1] },
    );
}

test "gateway route encodes FSK downlinks" {
    try expectEncoded(
        .{ .gateway = 1, .phy_payload = "\x60\x01", .frequency_hz = 868_800_000, .data_rate = .{ .fsk = .{ .bitrate = 50_000 } }, .timing = .immediate },
        &.{ "\"modu\":\"FSK\"", "\"datr\":50000" },
    );
}
