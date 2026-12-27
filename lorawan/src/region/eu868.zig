//! EU863-870 parameters for LoRaWAN 1.0.4 with RP002-1.0.4, limited to LoRa
//! and FSK data rates DR0–DR7.
//!
//! Port of lib/lorawan_region/eu868.ml. Verified against RP002-1.0.4 §2.4,
//! with timing defaults from §2.3.

const DataRate = @import("../gateway_core.zig").DataRate;

pub const min_frequency_hz: i64 = 863_000_000;
pub const max_frequency_hz: i64 = 870_000_000;

/// Checks the inclusive frequency bounds in Hz. Channel assignment and
/// occupied bandwidth are separate checks.
pub fn frequencyInBand(hz: i64) bool {
    return hz >= min_frequency_hz and hz <= max_frequency_hz;
}

pub const Channel = struct { frequency_hz: i64, min_dr: i64, max_dr: i64 };

/// Channels 0–2 in index order.
pub const default_channels = [_]Channel{
    .{ .frequency_hz = 868_100_000, .min_dr = 0, .max_dr = 5 },
    .{ .frequency_hz = 868_300_000, .min_dr = 0, .max_dr = 5 },
    .{ .frequency_hz = 868_500_000, .min_dr = 0, .max_dr = 5 },
};

fn lora(sf: i64, bw: i64) DataRate {
    return .{ .lora = .{ .spreading_factor = sf, .bandwidth_hz = bw } };
}

const data_rates = [_]DataRate{
    lora(12, 125_000), lora(11, 125_000), lora(10, 125_000), lora(9, 125_000),
    lora(8, 125_000),  lora(7, 125_000),  lora(7, 250_000),  .{ .fsk = .{ .bitrate = 50_000 } },
};

pub fn dataRateOfDr(dr: i64) ?DataRate {
    return if (dr < 0 or dr >= data_rates.len) null else data_rates[@intCast(dr)];
}

pub fn drOfDataRate(rate: DataRate) ?i64 {
    for (data_rates, 0..) |r, i| if (r.eql(rate)) return @intCast(i);
    return null;
}

pub fn validUplinkDr(dr: i64) bool {
    return dataRateOfDr(dr) != null;
}

/// Both directions support DR0–DR7 at the regional level. The actual channel
/// and radio configuration can restrict this set.
pub const validDownlinkDr = validUplinkDr;

pub const PayloadKind = enum { mac_payload, frm_payload };
pub const Repeater = enum { repeater_compatible, without_repeater };

/// Maximum size in bytes for the given DR. `mac_payload` includes FHDR,
/// optional FPort and FRMPayload. `frm_payload` assumes FPort is present and
/// subtracts the header, FPort and `fopts_length` (OCaml default 0).
/// Returns null for unsupported DRs or FOpts lengths outside 0–15.
pub fn maxPayloadSize(fopts_length: i64, repeater: Repeater, kind: PayloadKind, dr: i64) ?i64 {
    if (!validUplinkDr(dr) or fopts_length < 0 or fopts_length > 15) return null;
    const mac: i64 = switch (dr) {
        0, 1, 2 => 59,
        3 => 123,
        else => switch (repeater) {
            .repeater_compatible => 230,
            .without_repeater => 250,
        },
    };
    return switch (kind) {
        .mac_payload => mac,
        .frm_payload => mac - 8 - fopts_length,
    };
}

/// Checks a nonnegative byte count against `maxPayloadSize`. Frame layout
/// and port validation belong to the codec.
pub fn payloadFits(fopts_length: i64, repeater: Repeater, kind: PayloadKind, dr: i64, size: i64) bool {
    const limit = maxPayloadSize(fopts_length, repeater, kind, dr) orelse return false;
    return size >= 0 and size <= limit;
}

pub const default_rx1_dr_offset: i64 = 0;

/// Returns null for unsupported DRs or offsets outside 0–5.
pub fn rx1Dr(uplink_dr: i64, offset: i64) ?i64 {
    // For DR0–DR7, every row of table 14 is the uplink DR minus the offset,
    // floored at DR0.
    if (validUplinkDr(uplink_dr) and offset >= 0 and offset <= 5) return @max(0, uplink_dr - offset);
    return null;
}

/// Takes the preceding uplink channel frequency in Hz. `downlink_hz`, when
/// supplied, is the configured downlink frequency for that channel. An
/// out-of-band input frequency returns null.
pub fn rx1FrequencyHz(downlink_hz: ?i64, uplink_hz: i64) ?i64 {
    const hz = downlink_hz orelse uplink_hz;
    return if (frequencyInBand(uplink_hz) and frequencyInBand(hz)) hz else null;
}

pub const rx2_frequency_hz: i64 = 869_525_000;
pub const rx2_dr: i64 = 0;
pub const default_max_eirp_dbm: i64 = 16;

/// Signed EIRP offset from the end-device's Max EIRP, indexed by TXPower.
/// Returns null outside 0–7. Index 15 is the LinkADRReq no-change value.
pub fn txPowerOffsetDb(index: i64) ?i64 {
    return if (index >= 0 and index <= 7) -2 * index else null;
}

pub const DutyCycleSubBand = struct { lower_hz: i64, upper_hz: i64, duty_cycle_per_mille: i64 };

/// Reference data from ETSI EN 300 220-2 V3.2.1 table B.1, rows K, L, M, N,
/// P (869.4 MHz) and Q. Bounds are the published band edges. This table
/// describes the duty-cycle entries and does not enforce spectrum access.
pub const duty_cycle_sub_bands = [_]DutyCycleSubBand{
    .{ .lower_hz = 863_000_000, .upper_hz = 865_000_000, .duty_cycle_per_mille = 1 },
    .{ .lower_hz = 865_000_000, .upper_hz = 868_000_000, .duty_cycle_per_mille = 10 },
    .{ .lower_hz = 868_000_000, .upper_hz = 868_600_000, .duty_cycle_per_mille = 10 },
    .{ .lower_hz = 868_700_000, .upper_hz = 869_200_000, .duty_cycle_per_mille = 1 },
    .{ .lower_hz = 869_400_000, .upper_hz = 869_650_000, .duty_cycle_per_mille = 100 },
    .{ .lower_hz = 869_700_000, .upper_hz = 870_000_000, .duty_cycle_per_mille = 10 },
};

pub const receive_delay1_s: i64 = 1;
pub const receive_delay2_s: i64 = 2;
pub const join_accept_delay1_s: i64 = 5;
pub const join_accept_delay2_s: i64 = 6;

// RP002-1.0.4 §2.4.8 and §4.1.3 (SF9 beacon layout).
pub const beacon_frequency_hz: i64 = 869_525_000;
pub const beacon_dr: i64 = 3;
pub const default_ping_slot_frequency_hz: i64 = 869_525_000;

// ADR-0013 §2.4 selects the beacon DR for ping slots, consistent with
// EU868_PING_SLOT_CHANNEL_DR in Semtech LoRaMac-node RegionEU868.h.
pub const default_ping_slot_dr: i64 = beacon_dr;
pub const beacon_frame_length: i64 = 17;

/// Basic Station `bcning` layout: byte offsets of `Time` and `GwSpecific`,
/// then the beacon PDU length (Basic Station 2.0.6 LNS Protocol,
/// router_config.bcning).
pub const beacon_layout = [3]i64{ 2, 8, beacon_frame_length };

// PORT STATUS
// source: lib/lorawan_region/eu868.ml (+ .mli)
// status: complete
// divergences: `?fopts_length`/`?downlink_hz` → explicit arguments (0 /
//   null); `beacon_layout` is a `[3]i64`.
