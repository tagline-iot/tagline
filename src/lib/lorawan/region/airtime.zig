//! Packet time on air, rounded up to whole microseconds.
//!
//! Port of lib/lorawan_region/airtime.ml.

const DataRate = @import("../gateway_core.zig").DataRate;

pub const Header = enum { explicit, implicit };

fn ceilDiv(numerator: i64, denominator: i64) i64 {
    return @divTrunc(numerator - 1, denominator) + 1;
}

pub const Options = struct {
    data_rate: DataRate,
    coding_rate: i64,
    preamble: i64,
    header: Header,
    crc: bool,
    payload_length: i64,
};

/// `payload_length` is the PHY payload byte count (0–255). `preamble` is the
/// programmed length in LoRa symbols or FSK bytes (1–65535). LoRa uses
/// SF7–SF12 and a positive bandwidth, enables low-data-rate optimization at
/// symbol durations exceeding 16 ms, and takes a coding-rate denominator of
/// 5–8. FSK uses a positive bitrate, a three-byte sync word, and a one-byte
/// length field in `explicit` mode. FSK ignores `coding_rate`. Invalid inputs
/// return null.
pub fn timeOnAirUs(o: Options) ?i64 {
    if (o.preamble <= 0 or o.preamble > 65_535 or o.payload_length < 0 or o.payload_length > 255) return null;
    switch (o.data_rate) {
        .lora => |l| {
            const sf = l.spreading_factor;
            if (sf < 7 or sf > 12 or l.bandwidth_hz <= 0 or o.coding_rate < 5 or o.coding_rate > 8) return null;
            // SX1276/77/78/79 datasheet §4.1.1.7. Keep the preamble's
            // 4.25-symbol overhead exact by counting quarter-symbols.
            const chips = @as(i64, 1) << @intCast(sf);
            const de: i64 = if (l.bandwidth_hz < @divTrunc(chips * 1_000, 16)) 2 else 0;
            const ih: i64 = switch (o.header) {
                .explicit => 0,
                .implicit => 20,
            };
            const crc_bits: i64 = if (o.crc) 16 else 0;
            const numerator = @max(0, 8 * o.payload_length - 4 * sf + 28 + crc_bits - ih);
            const denominator = 4 * (sf - de);
            const blocks = @divTrunc(numerator + denominator - 1, denominator);
            const quarter_symbols = 4 * (o.preamble + 8 + blocks * o.coding_rate) + 17;
            return ceilDiv(quarter_symbols * (chips * 250_000), l.bandwidth_hz);
        },
        .fsk => |f| {
            if (f.bitrate <= 0) return null;
            // RP002-1.0.4 §4.2.1: three-byte sync, one-byte variable length
            // field and two-byte CRC. Fixed-length packets omit the length.
            const header_bytes: i64 = switch (o.header) {
                .explicit => 1,
                .implicit => 0,
            };
            const crc_bytes: i64 = if (o.crc) 2 else 0;
            const bytes = o.preamble + 3 + header_bytes + o.payload_length + crc_bytes;
            return ceilDiv(bytes * 8_000_000, f.bitrate);
        },
    }
}

// PORT STATUS
// source: lib/lorawan_region/airtime.ml (+ .mli)
// status: complete
// divergences: labelled arguments → `Options`.
