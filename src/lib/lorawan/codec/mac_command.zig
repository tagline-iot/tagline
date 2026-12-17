//! Pure LoRaWAN L2 1.0.4 MAC command codec (TS001-1.0.4, section 5).
//!
//! This codec covers CIDs 0x02–0x0A, 0x0D and 0x10–0x13 (section 12).
//! Deprecated BeaconTimingReq (0x12) is decode-only.
//!
//! Divergences: the OCaml bounded-int modules (`Uint8`, `Nibble`, `Uint3`,
//! `Channel_mask`, `Frequency`, `Snr`) are Zig integer types with
//! `ofInt(T, value)` as the checked constructor. Command lists are a
//! fixed-capacity `CommandList` (at most one command per input byte), and
//! encoding writes into a caller buffer of at least
//! `max_command_bytes * commands.len` bytes. Wire layouts: TS001-1.0.4,
//! sections 1.1 and 5.

const std = @import("std");
const Result = @import("../../result.zig").Result;
const equal = @import("../../compat/equal.zig").eql;

/// A raw octet, [0..255].
pub const Uint8 = u8;
/// [0..15], used for wire indexes such as DataRate and TXPower.
pub const Nibble = u4;
/// [0..7], used for ChMaskCntl and RX1DROffset.
pub const Uint3 = u3;
/// Raw 16-bit ChMask, [0..65535].
pub const ChannelMask = u16;
/// Unsigned 24-bit frequency in units of 100 Hz. Zero in NewChannelReq
/// disables the channel.
pub const Frequency = u24;
/// DevStatus SNR in dB, [-32..31].
pub const Snr = i6;

/// The `of_int` / `of_100_hz` / `of_db` constructors: null when out of range.
pub fn ofInt(comptime T: type, value: i64) ?T {
    return std.math.cast(T, value);
}

pub const DwellTime = enum { no_limit, ms_400 };

pub const Uplink = union(enum) {
    link_check_req,
    link_adr_ans: struct { channel_mask_ack: bool, data_rate_ack: bool, power_ack: bool },
    duty_cycle_ans,
    rx_param_setup_ans: struct { channel_ack: bool, rx2_data_rate_ack: bool, rx1_dr_offset_ack: bool },
    dev_status_ans: struct { battery: Uint8, snr: Snr },
    new_channel_ans: struct { frequency_ok: bool, data_rate_range_ok: bool },
    rx_timing_setup_ans,
    tx_param_setup_ans,
    dl_channel_ans: struct { frequency_ok: bool, uplink_frequency_exists: bool },
    device_time_req,
    ping_slot_info_req: struct { periodicity: Uint3 },
    ping_slot_channel_ans: struct { data_rate_ok: bool, channel_frequency_ok: bool },
    beacon_timing_req,
    beacon_freq_ans: struct { beacon_frequency_ok: bool },
};

pub const Downlink = union(enum) {
    /// Raw margin in dB. The wire value 255 is reserved.
    link_check_ans: struct { margin: Uint8, gateway_count: Uint8 },
    link_adr_req: struct { data_rate: Nibble, tx_power: Nibble, channel_mask: ChannelMask, channel_mask_control: Uint3, nb_trans: Nibble },
    duty_cycle_req: struct { max_duty_cycle: Nibble },
    rx_param_setup_req: struct { rx1_dr_offset: Uint3, rx2_data_rate: Nibble, frequency: Frequency },
    dev_status_req,
    new_channel_req: struct { channel_index: Uint8, frequency: Frequency, min_data_rate: Nibble, max_data_rate: Nibble },
    /// Raw Del code. Both 0 and 1 represent one second.
    rx_timing_setup_req: struct { delay: Nibble },
    /// MaxEIRP is the wire index in TS001-1.0.4 Table 48.
    tx_param_setup_req: struct { downlink_dwell_time: DwellTime, uplink_dwell_time: DwellTime, max_eirp: Nibble },
    dl_channel_req: struct { channel_index: Uint8, frequency: Frequency },
    /// Interpret `gps_seconds` as unsigned seconds since the GPS epoch.
    /// `fractional_seconds` counts increments of 1/256 second.
    device_time_ans: struct { gps_seconds: u32, fractional_seconds: Uint8 },
    ping_slot_info_ans,
    ping_slot_channel_req: struct { frequency: Frequency, data_rate: Nibble },
    beacon_freq_req: struct { frequency: Frequency },
};

/// 255 bytes. This is a codec-wide allocation bound. The caller checks the
/// applicable frame, FOpts and regional size limits.
pub const max_input_bytes: usize = 255;

/// The widest encoded command (CID included).
pub const max_command_bytes: usize = 6;

/// OCaml `'command list` for decoded commands: at most one per input byte.
pub fn CommandList(comptime T: type) type {
    return struct {
        buffer: [max_input_bytes]T = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn items(self: *const Self) []const T {
            return self.buffer[0..self.len];
        }

        pub fn fromSlice(commands: []const T) Self {
            var list: Self = .{};
            @memcpy(list.buffer[0..commands.len], commands);
            list.len = commands.len;
            return list;
        }

        fn append(self: *Self, command: T) void {
            self.buffer[self.len] = command;
            self.len += 1;
        }

        pub fn eql(a: Self, b: Self) bool {
            return equal(a.items(), b.items());
        }
    };
}

pub const Error = union(enum) {
    too_large: struct { length: usize },
    unknown_cid: struct { offset: usize, cid: u8 },
    /// Offsets are zero-based CID positions. `needed` and `available` count
    /// bytes from that position, including the CID.
    truncated: struct { offset: usize, cid: u8, needed: usize, available: usize },
};

pub const StopReason = union(enum) {
    unknown_cid: Uint8,
    proprietary_cid: Uint8,
    truncated_command: struct { cid: Uint8, needed: usize, available: usize },
};

pub const DecodeStatus = union(enum) {
    complete,
    /// Zero-based CID offset. Lengths include the CID.
    stopped: struct { reason: StopReason, offset: usize },
};

pub fn Decoded(comptime T: type) type {
    return struct { commands: CommandList(T), status: DecodeStatus };
}

pub const TooLarge = struct { length: usize };

const Cid = enum {
    link_check,
    link_adr,
    duty_cycle,
    rx_param_setup,
    dev_status,
    new_channel,
    rx_timing_setup,
    tx_param_setup,
    dl_channel,
    device_time,
    ping_slot_info,
    ping_slot_channel,
    beacon_freq,
};

const Layout = struct { cid: Cid, uplink: usize, downlink: usize };

/// Payload widths by direction, excluding the CID.
fn layout(cid: u8) ?Layout {
    return switch (cid) {
        0x02 => .{ .cid = .link_check, .uplink = 0, .downlink = 2 },
        0x03 => .{ .cid = .link_adr, .uplink = 1, .downlink = 4 },
        0x04 => .{ .cid = .duty_cycle, .uplink = 0, .downlink = 1 },
        0x05 => .{ .cid = .rx_param_setup, .uplink = 1, .downlink = 4 },
        0x06 => .{ .cid = .dev_status, .uplink = 2, .downlink = 0 },
        0x07 => .{ .cid = .new_channel, .uplink = 1, .downlink = 5 },
        0x08 => .{ .cid = .rx_timing_setup, .uplink = 0, .downlink = 1 },
        0x09 => .{ .cid = .tx_param_setup, .uplink = 0, .downlink = 1 },
        0x0a => .{ .cid = .dl_channel, .uplink = 1, .downlink = 4 },
        0x0d => .{ .cid = .device_time, .uplink = 0, .downlink = 5 },
        // TS001-1.0.4 §12.1–12.3. The deprecated uplink-only CID is handled separately.
        0x10 => .{ .cid = .ping_slot_info, .uplink = 1, .downlink = 0 },
        0x11 => .{ .cid = .ping_slot_channel, .uplink = 1, .downlink = 4 },
        0x13 => .{ .cid = .beacon_freq, .uplink = 1, .downlink = 3 },
        else => null,
    };
}

fn bit(comptime n: u3, value: u8) bool {
    return value & (@as(u8, 1) << n) != 0;
}

fn lowNibble(value: u8) u4 {
    return @truncate(value);
}

fn highNibble(value: u8) u4 {
    return @truncate(value >> 4);
}

fn readFrequency(bytes: []const u8) Frequency {
    return std.mem.readInt(u24, bytes[0..3], .little);
}

/// `bytes` starts after the CID.
fn readUplink(cid: Cid, bytes: []const u8) Uplink {
    return switch (cid) {
        .link_check => .link_check_req,
        .link_adr => .{ .link_adr_ans = .{ .channel_mask_ack = bit(0, bytes[0]), .data_rate_ack = bit(1, bytes[0]), .power_ack = bit(2, bytes[0]) } },
        .duty_cycle => .duty_cycle_ans,
        .rx_param_setup => .{ .rx_param_setup_ans = .{ .channel_ack = bit(0, bytes[0]), .rx2_data_rate_ack = bit(1, bytes[0]), .rx1_dr_offset_ack = bit(2, bytes[0]) } },
        .dev_status => .{ .dev_status_ans = .{ .battery = bytes[0], .snr = @bitCast(@as(u6, @truncate(bytes[1]))) } },
        .new_channel => .{ .new_channel_ans = .{ .frequency_ok = bit(0, bytes[0]), .data_rate_range_ok = bit(1, bytes[0]) } },
        .rx_timing_setup => .rx_timing_setup_ans,
        .tx_param_setup => .tx_param_setup_ans,
        .dl_channel => .{ .dl_channel_ans = .{ .frequency_ok = bit(0, bytes[0]), .uplink_frequency_exists = bit(1, bytes[0]) } },
        .device_time => .device_time_req,
        .ping_slot_info => .{ .ping_slot_info_req = .{ .periodicity = @truncate(bytes[0]) } },
        .ping_slot_channel => .{ .ping_slot_channel_ans = .{ .data_rate_ok = bit(1, bytes[0]), .channel_frequency_ok = bit(0, bytes[0]) } },
        .beacon_freq => .{ .beacon_freq_ans = .{ .beacon_frequency_ok = bit(0, bytes[0]) } },
    };
}

/// `bytes` starts after the CID.
fn readDownlink(cid: Cid, bytes: []const u8) Downlink {
    return switch (cid) {
        .link_check => .{ .link_check_ans = .{ .margin = bytes[0], .gateway_count = bytes[1] } },
        .link_adr => .{ .link_adr_req = .{
            .data_rate = highNibble(bytes[0]),
            .tx_power = lowNibble(bytes[0]),
            .channel_mask = std.mem.readInt(u16, bytes[1..3], .little),
            .channel_mask_control = @truncate(highNibble(bytes[3])),
            .nb_trans = lowNibble(bytes[3]),
        } },
        .duty_cycle => .{ .duty_cycle_req = .{ .max_duty_cycle = lowNibble(bytes[0]) } },
        .rx_param_setup => .{ .rx_param_setup_req = .{
            .rx1_dr_offset = @truncate(highNibble(bytes[0])),
            .rx2_data_rate = lowNibble(bytes[0]),
            .frequency = readFrequency(bytes[1..]),
        } },
        .dev_status => .dev_status_req,
        .new_channel => .{ .new_channel_req = .{
            .channel_index = bytes[0],
            .frequency = readFrequency(bytes[1..]),
            .min_data_rate = lowNibble(bytes[4]),
            .max_data_rate = highNibble(bytes[4]),
        } },
        .rx_timing_setup => .{ .rx_timing_setup_req = .{ .delay = lowNibble(bytes[0]) } },
        .tx_param_setup => .{ .tx_param_setup_req = .{
            .downlink_dwell_time = if (bit(5, bytes[0])) .ms_400 else .no_limit,
            .uplink_dwell_time = if (bit(4, bytes[0])) .ms_400 else .no_limit,
            .max_eirp = lowNibble(bytes[0]),
        } },
        .dl_channel => .{ .dl_channel_req = .{ .channel_index = bytes[0], .frequency = readFrequency(bytes[1..]) } },
        .device_time => .{ .device_time_ans = .{ .gps_seconds = std.mem.readInt(u32, bytes[0..4], .little), .fractional_seconds = bytes[4] } },
        .ping_slot_info => .ping_slot_info_ans,
        .ping_slot_channel => .{ .ping_slot_channel_req = .{ .frequency = readFrequency(bytes[0..]), .data_rate = lowNibble(bytes[3]) } },
        .beacon_freq => .{ .beacon_freq_req = .{ .frequency = readFrequency(bytes[0..]) } },
    };
}

/// Decode the known prefix in wire order, ignoring RFU bits. Stops at the
/// first unknown or truncated command. Only oversize input returns an error.
pub fn decodeUplink(bytes: []const u8) Result(Decoded(Uplink), TooLarge) {
    if (bytes.len > max_input_bytes) return .{ .err = .{ .length = bytes.len } };
    var decoded: Decoded(Uplink) = .{ .commands = .{}, .status = .complete };
    var offset: usize = 0;
    while (offset != bytes.len) {
        const cid = bytes[offset];
        // TS001-1.0.4 §12.4, deprecated BeaconTimingReq.
        const width: usize, const command: ?Cid = if (cid == 0x12) .{ 0, null } else if (layout(cid)) |l| .{ l.uplink, l.cid } else {
            const reason: StopReason = if (cid >= 0x80) .{ .proprietary_cid = cid } else .{ .unknown_cid = cid };
            decoded.status = .{ .stopped = .{ .reason = reason, .offset = offset } };
            break;
        };
        const needed = 1 + width;
        const available = bytes.len - offset;
        if (available < needed) {
            decoded.status = .{ .stopped = .{ .reason = .{ .truncated_command = .{ .cid = cid, .needed = needed, .available = available } }, .offset = offset } };
            break;
        }
        decoded.commands.append(if (command) |c| readUplink(c, bytes[offset + 1 ..]) else .beacon_timing_req);
        offset += needed;
    }
    return .{ .ok = decoded };
}

pub fn decodeDownlink(bytes: []const u8) Result(CommandList(Downlink), Error) {
    if (bytes.len > max_input_bytes) return .{ .err = .{ .too_large = .{ .length = bytes.len } } };
    var commands: CommandList(Downlink) = .{};
    var offset: usize = 0;
    while (offset != bytes.len) {
        const cid = bytes[offset];
        const l = layout(cid) orelse return .{ .err = .{ .unknown_cid = .{ .offset = offset, .cid = cid } } };
        const needed = 1 + l.downlink;
        const available = bytes.len - offset;
        if (available < needed) return .{ .err = .{ .truncated = .{ .offset = offset, .cid = cid, .needed = needed, .available = available } } };
        commands.append(readDownlink(l.cid, bytes[offset + 1 ..]));
        offset += needed;
    }
    return .{ .ok = commands };
}

const Cursor = struct {
    out: []u8,
    len: usize = 0,

    fn byte(self: *Cursor, value: u8) void {
        self.out[self.len] = value;
        self.len += 1;
    }
    fn int(self: *Cursor, comptime T: type, value: T) void {
        const n = @divExact(@bitSizeOf(T), 8);
        std.mem.writeInt(T, self.out[self.len..][0..n], value, .little);
        self.len += n;
    }
};

fn flag(comptime n: u3, enabled: bool) u8 {
    return if (enabled) @as(u8, 1) << n else 0;
}

fn packNibbles(high: u4, low: u4) u8 {
    return (@as(u8, high) << 4) | low;
}

fn writeUplink(c: *Cursor, command: Uplink) void {
    switch (command) {
        .link_check_req => c.byte(0x02),
        .link_adr_ans => |a| {
            c.byte(0x03);
            c.byte(flag(0, a.channel_mask_ack) | flag(1, a.data_rate_ack) | flag(2, a.power_ack));
        },
        .duty_cycle_ans => c.byte(0x04),
        .rx_param_setup_ans => |a| {
            c.byte(0x05);
            c.byte(flag(0, a.channel_ack) | flag(1, a.rx2_data_rate_ack) | flag(2, a.rx1_dr_offset_ack));
        },
        .dev_status_ans => |a| {
            c.byte(0x06);
            c.byte(a.battery);
            c.byte(@as(u6, @bitCast(a.snr)));
        },
        .new_channel_ans => |a| {
            c.byte(0x07);
            c.byte(flag(0, a.frequency_ok) | flag(1, a.data_rate_range_ok));
        },
        .rx_timing_setup_ans => c.byte(0x08),
        .tx_param_setup_ans => c.byte(0x09),
        .dl_channel_ans => |a| {
            c.byte(0x0a);
            c.byte(flag(0, a.frequency_ok) | flag(1, a.uplink_frequency_exists));
        },
        .device_time_req => c.byte(0x0d),
        .ping_slot_info_req => |a| {
            c.byte(0x10);
            c.byte(a.periodicity);
        },
        .ping_slot_channel_ans => |a| {
            c.byte(0x11);
            c.byte(flag(0, a.channel_frequency_ok) | flag(1, a.data_rate_ok));
        },
        .beacon_timing_req => {},
        .beacon_freq_ans => |a| {
            c.byte(0x13);
            c.byte(flag(0, a.beacon_frequency_ok));
        },
    }
}

fn writeDownlink(c: *Cursor, command: Downlink) void {
    switch (command) {
        .link_check_ans => |a| {
            c.byte(0x02);
            c.byte(a.margin);
            c.byte(a.gateway_count);
        },
        .link_adr_req => |a| {
            c.byte(0x03);
            c.byte(packNibbles(a.data_rate, a.tx_power));
            c.int(u16, a.channel_mask);
            c.byte(packNibbles(a.channel_mask_control, a.nb_trans));
        },
        .duty_cycle_req => |a| {
            c.byte(0x04);
            c.byte(a.max_duty_cycle);
        },
        .rx_param_setup_req => |a| {
            c.byte(0x05);
            c.byte(packNibbles(a.rx1_dr_offset, a.rx2_data_rate));
            c.int(u24, a.frequency);
        },
        .dev_status_req => c.byte(0x06),
        .new_channel_req => |a| {
            c.byte(0x07);
            c.byte(a.channel_index);
            c.int(u24, a.frequency);
            c.byte(packNibbles(a.max_data_rate, a.min_data_rate));
        },
        .rx_timing_setup_req => |a| {
            c.byte(0x08);
            c.byte(a.delay);
        },
        .tx_param_setup_req => |a| {
            c.byte(0x09);
            c.byte(flag(5, a.downlink_dwell_time == .ms_400) | flag(4, a.uplink_dwell_time == .ms_400) | a.max_eirp);
        },
        .dl_channel_req => |a| {
            c.byte(0x0a);
            c.byte(a.channel_index);
            c.int(u24, a.frequency);
        },
        .device_time_ans => |a| {
            c.byte(0x0d);
            c.int(u32, a.gps_seconds);
            c.byte(a.fractional_seconds);
        },
        .ping_slot_info_ans => c.byte(0x10),
        .ping_slot_channel_req => |a| {
            c.byte(0x11);
            c.int(u24, a.frequency);
            c.byte(a.data_rate);
        },
        .beacon_freq_req => |a| {
            c.byte(0x13);
            c.int(u24, a.frequency);
        },
    }
}

/// Encode commands in list order, setting RFU bits to zero. Field types
/// guarantee representability. Callers keep the result within the applicable
/// frame and decoder size limits. Deprecated `beacon_timing_req` is omitted.
/// Returns the written prefix of `out`.
pub fn encodeUplink(commands: []const Uplink, out: []u8) []u8 {
    var cursor: Cursor = .{ .out = out };
    for (commands) |command| writeUplink(&cursor, command);
    return out[0..cursor.len];
}

pub fn encodeDownlink(commands: []const Downlink, out: []u8) []u8 {
    var cursor: Cursor = .{ .out = out };
    for (commands) |command| writeDownlink(&cursor, command);
    return out[0..cursor.len];
}

// PORT STATUS
// source: lib/lorawan_codec/mac_command.ml (+ .mli)
// todos: 0    confidence: high
// note: bounded-int modules → Zig int types; lists → CommandList; Buffer → caller slice
