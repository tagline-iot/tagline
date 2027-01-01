//! Class A downlink frame validation and encoding.
//! OCaml `lib/lns_runtime/class_a.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Crypto = @import("lorawan").crypto;
const Phy = @import("lorawan").codec.PhyPayload;
const Eu868 = @import("lorawan").region.Eu868;
const GatewayCore = @import("lorawan").gateway_core;

/// EU868 regional payload-limit check for a downlink frame.
pub fn fits(data_rate: GatewayCore.DataRate, has_port: bool, payload_length: i64, fopts_length: i64) bool {
    if (fopts_length > 15) return false;
    const dr = Eu868.drOfDataRate(data_rate) orelse return false;
    return if (has_port)
        Eu868.payloadFits(fopts_length, .without_repeater, .frm_payload, dr, payload_length)
    else
        Eu868.payloadFits(0, .without_repeater, .mac_payload, dr, 7 + fopts_length);
}

/// The longest application payload that a frame without FOpts can carry.
pub fn maxPayload(data_rate: GatewayCore.DataRate) i64 {
    const dr = Eu868.drOfDataRate(data_rate) orelse return 0;
    return Eu868.maxPayloadSize(0, .without_repeater, .frm_payload, dr) orelse 0;
}

/// Encodes and authenticates a claimed downlink. The returned bytes belong
/// to `arena`; secret key copies are wiped before returning.
pub fn frame(
    arena: Allocator,
    claim: Store.DownlinkTx.Claimed,
    data_rate: GatewayCore.DataRate,
    fopts: []const u8,
    dev_addr: Domain.DevAddr,
    counter: i64,
    network: []const u8,
    application: []const u8,
) (Allocator.Error || Store.Error)![]const u8 {
    if (counter > 0xffff_ffff) return error.CounterExhausted;
    if (!fits(data_rate, claim.fport != null, @intCast(claim.payload.len), @intCast(fopts.len))) return error.InvalidFrame;

    var network_key = switch (Crypto.Key.ofString(network)) {
        .ok => |key| key,
        .err => return error.InvalidFrame,
    };
    defer network_key.wipe();
    var application_key = switch (Crypto.Key.ofString(application)) {
        .ok => |key| key,
        .err => return error.InvalidFrame,
    };
    defer application_key.wipe();

    const ciphertext = try arena.alloc(u8, claim.payload.len);
    const encrypted = Crypto.Payload.encrypt(
        ciphertext,
        .downlink,
        &application_key,
        &network_key,
        dev_addr.bits,
        @truncate(@as(u64, @bitCast(counter))),
        claim.fport orelse 0,
        claim.payload,
    );
    if (encrypted == .err) return error.InvalidFrame;

    const data = switch (Phy.data(
        Phy.DownlinkFlags,
        .{ .adr = false, .ack = claim.ack_required, .f_pending = false },
        dev_addr.bits,
        @intCast(@as(u64, @bitCast(counter)) & 0xffff),
        fopts,
        claim.fport,
        ciphertext,
    )) {
        .ok => |value| value,
        .err => return error.InvalidFrame,
    };
    const zero_mic = [_]u8{ 0, 0, 0, 0 };
    const packet = switch (Phy.make(&zero_mic, .{ .unconfirmed_data_down = data })) {
        .ok => |value| value,
        .err => return error.InvalidFrame,
    };
    var wire_buffer: [Phy.max_phy_payload_bytes]u8 = undefined;
    const unsigned = Phy.encode(packet, &wire_buffer);
    const body = unsigned[0 .. unsigned.len - 4];
    const mic = switch (Crypto.Mic.dataDownlink(&network_key, dev_addr.bits, @truncate(@as(u64, @bitCast(counter))), body)) {
        .ok => |value| value,
        .err => return error.InvalidFrame,
    };
    const output = try arena.alloc(u8, body.len + mic.len);
    @memcpy(output[0..body.len], body);
    @memcpy(output[body.len..], &mic);
    return output;
}
