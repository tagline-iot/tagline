//! LoRaWAN Class B unicast ping-slot randomization (TS001-1.0.4 §11.2).

const std = @import("std");
const Aes128 = std.crypto.core.aes.Aes128;

/// `beacon_time` is the beacon's unsigned GPS seconds field and `dev_addr` is
/// the unsigned address bit pattern. The result is in
/// [0 .. (2^(5 + periodicity) - 1)]. `periodicity` is 0–7; the OCaml raised
/// Invalid_argument outside that range, here the type makes it impossible.
pub fn offset(beacon_time: u32, dev_addr: u32, periodicity: u3) u32 {
    var block: [16]u8 = @splat(0);
    std.mem.writeInt(u32, block[0..4], beacon_time, .little);
    std.mem.writeInt(u32, block[4..8], dev_addr, .little);
    var random: [16]u8 = undefined;
    Aes128.initEnc(@splat(0)).encrypt(&random, &block);
    const value: u32 = std.mem.readInt(u16, random[0..2], .little);
    return value % (@as(u32, 1) << (@as(u5, 5) + periodicity));
}

// PORT STATUS
// source: lib/lorawan_crypto/ping_slot.ml (+ .mli)
// todos: 0    confidence: high
// note: periodicity: int + Invalid_argument → u3 (PORTING.md §10 divergence row)
