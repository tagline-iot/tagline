//! The LoRaWAN protocol: frames, cryptography, regional parameters, and the
//! two gateway protocols (Semtech UDP and Basic Station). Pure code: no
//! sockets, event loop, storage, logging or network server policy.

const std = @import("std");

/// PHYPayload and MAC commands.
pub const codec = @import("codec.zig");
/// Session keys, MICs, payload encryption, Join-Accept, ping slots.
pub const crypto = @import("crypto.zig");
/// EU868 parameters and time on air.
pub const region = @import("region.zig");
/// Uplinks and downlinks as every gateway protocol sees them.
pub const gateway_core = @import("gateway_core.zig");
/// LoRa Basics Station messages.
pub const basic_station = @import("basic_station.zig");
/// Semtech UDP (GWMP) datagrams.
pub const gwmp = @import("gwmp/gwmp.zig");
/// The JSON inside GWMP datagrams.
pub const gwmp_json = @import("gwmp/gwmp_json.zig");
/// GWMP gateway table and replies, without a socket.
pub const udp_session = @import("gwmp/udp_session.zig");
/// GWMP to and from `gateway_core`.
pub const udp_uplink = @import("gwmp/udp_uplink.zig");
/// The gateway table as text, to hand it to another process.
pub const gateway_snapshot = @import("gwmp/gateway_snapshot.zig");

test {
    inline for (.{
        codec,       codec.PhyPayload, codec.MacCommand, crypto,         crypto.Key,
        crypto.Cmac, crypto.Join,      crypto.Mic,       crypto.Payload, crypto.PingSlot,
        region,      region.Airtime,   region.Eu868,     gateway_core,   basic_station,
        gwmp,        gwmp_json,        udp_session,      udp_uplink,     gateway_snapshot,
    }) |module| std.testing.refAllDecls(module);
    _ = @import("basic_station/test/basic_station_test.zig");
    _ = @import("codec/test/mac_command_test.zig");
    _ = @import("codec/test/phy_payload_test.zig");
    _ = @import("crypto/test/cmac_test.zig");
    _ = @import("crypto/test/join_test.zig");
    _ = @import("crypto/test/mic_test.zig");
    _ = @import("crypto/test/payload_test.zig");
    _ = @import("crypto/test/ping_slot_acceptance.zig");
    _ = @import("gateway_core/test/gateway_core_test.zig");
    _ = @import("gwmp/test/gateway_snapshot_test.zig");
    _ = @import("gwmp/test/gwmp_json_test.zig");
    _ = @import("gwmp/test/gwmp_test.zig");
    _ = @import("gwmp/test/udp_session_test.zig");
    _ = @import("region/test/airtime_acceptance.zig");
    _ = @import("region/test/eu868_test.zig");
    _ = @import("test/codec_crypto_test.zig");
}
