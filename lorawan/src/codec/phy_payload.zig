//! Pure PHYPayload codec, based on LoRaWAN L2 1.0.4 sections 2, 4 and 6.2,
//! with structural support for RejoinRequest from LoRaWAN 1.1 section 6.2.4.
//!
//! EUIs and DevAddr use unsigned bit patterns in `u64` and `u32`. For
//! example, DevAddr `0x01020304` appears as bytes `04 03 02 01` on the wire.
//! Format with `{x:0>16}` for EUIs and `{x:0>8}` for DevAddr to get
//! conventional hexadecimal order.
//!
//! Session processing owns authentication, freshness, full frame counters,
//! MAC-version rules (including reserved FPort ranges and whether rejoin is
//! allowed), payload decryption and regional/data-rate limits. Keep the
//! original wire bytes for MIC verification.
//!
//! Lifetimes: every byte slice in a value from `decode` borrows the `raw`
//! argument, and values from `make`/`data` borrow their arguments
//! (LIFETIMES class BORROW_PARAM). Copy before the input is released.
//!
//! Divergence: the OCaml `private` records are plain structs here; build them
//! only through `data`, `make` and `decode`, which enforce the invariants.
//! Fields the OCaml range-checked at run time (DevNonce, NetID, RJcount0/1)
//! are typed `u16`/`u24`, so those checks are enforced by the type system.

const std = @import("std");
const Result = @import("compat").Result;

pub const MType = enum(u3) {
    join_request = 0,
    join_accept = 1,
    unconfirmed_data_up = 2,
    unconfirmed_data_down = 3,
    confirmed_data_up = 4,
    confirmed_data_down = 5,
    rejoin_request = 6,
    proprietary = 7,
};

pub const Major = enum { r1 };
pub const Mhdr = struct { mtype: MType, major: Major };

pub const Error = union(enum) {
    /// Lengths are total PHYPayload lengths in bytes.
    truncated: struct { needed: usize, available: usize },
    /// A numeric MType outside [0..7], possible only via `mtypeOfInt`.
    invalid_mtype: i64,
    invalid_length: usize,
    unsupported_major: u8,
    too_large: struct { length: usize, max: usize },
    /// Static message text.
    malformed: []const u8,
};

pub fn mtypeOfInt(value: i64) Result(MType, Error) {
    if (value < 0 or value > 7) return .{ .err = .{ .invalid_mtype = value } };
    return .{ .ok = @fromBackingInt(@intCast(value)) };
}

pub fn mtypeToInt(mtype: MType) u8 {
    return @backingInt(mtype);
}

pub const UplinkFlags = struct { adr: bool, adr_ack_req: bool, ack: bool, class_b: bool };
pub const DownlinkFlags = struct { adr: bool, ack: bool, f_pending: bool };

pub fn Fctrl(comptime Flags: type) type {
    return struct { flags: Flags, fopts_len: u4 };
}

pub fn Fhdr(comptime Flags: type) type {
    return struct { dev_addr: u32, fctrl: Fctrl(Flags), fcnt16: u16, fopts: []const u8 };
}

pub fn Data(comptime Flags: type) type {
    return struct { fhdr: Fhdr(Flags), fport: ?u8, frm_payload: []const u8 };
}

fn malformed(comptime T: type, message: []const u8) Result(T, Error) {
    return .{ .err = .{ .malformed = message } };
}

/// Derives FOptsLen from FOpts. Checks FCnt16 and FPort ranges, the 15-byte
/// FOpts limit, FPort presence for a nonempty FRMPayload, and the exclusion
/// between FPort 0 and nonempty FOpts.
pub fn data(
    comptime Flags: type,
    flags: Flags,
    dev_addr: u32,
    fcnt16: i64,
    fopts: []const u8,
    fport: ?i64,
    frm_payload: []const u8,
) Result(Data(Flags), Error) {
    const R = Data(Flags);
    if (fcnt16 < 0 or fcnt16 > 0xffff) return malformed(R, "FCnt16 out of range");
    if (fopts.len > 15) return malformed(R, "FOpts exceeds 15 bytes");
    if (fport) |port| {
        if (port == 0 and fopts.len != 0) return malformed(R, "FPort 0 with nonempty FOpts");
        if (port < 0 or port > 0xff) return malformed(R, "FPort out of range");
    } else if (frm_payload.len != 0) return malformed(R, "FRMPayload requires FPort");
    return .{ .ok = .{
        .fhdr = .{
            .dev_addr = dev_addr,
            .fctrl = .{ .flags = flags, .fopts_len = @intCast(fopts.len) },
            .fcnt16 = @intCast(fcnt16),
            .fopts = fopts,
        },
        .fport = if (fport) |port| @intCast(port) else null,
        .frm_payload = frm_payload,
    } };
}

pub const JoinRequest = struct { join_eui: u64, dev_eui: u64, dev_nonce: u16 };
pub const RejoinNet = struct { net_id: u24, dev_eui: u64, rj_count0: u16 };
pub const RejoinJoin = struct { join_eui: u64, dev_eui: u64, rj_count1: u16 };

pub const RejoinRequest = union(enum) {
    type0: RejoinNet,
    type1: RejoinJoin,
    type2: RejoinNet,
};

pub const Payload = union(enum) {
    join_request: JoinRequest,
    /// 16 or 32 bytes of ciphertext, including the encrypted MIC.
    join_accept: []const u8,
    unconfirmed_data_up: Data(UplinkFlags),
    unconfirmed_data_down: Data(DownlinkFlags),
    confirmed_data_up: Data(UplinkFlags),
    confirmed_data_down: Data(DownlinkFlags),
    rejoin_request: RejoinRequest,
    /// Opaque MACPayload under the PHYPayload envelope with a trailing MIC.
    proprietary: []const u8,

    fn mtype(self: Payload) MType {
        return switch (self) {
            .join_request => .join_request,
            .join_accept => .join_accept,
            .unconfirmed_data_up => .unconfirmed_data_up,
            .unconfirmed_data_down => .unconfirmed_data_down,
            .confirmed_data_up => .confirmed_data_up,
            .confirmed_data_down => .confirmed_data_down,
            .rejoin_request => .rejoin_request,
            .proprietary => .proprietary,
        };
    }
};

/// `mic` contains exactly four uninterpreted bytes in wire order when
/// present. JoinAccept keeps these bytes within its ciphertext, so its `mic`
/// is null.
pub const PhyPayload = struct {
    mhdr: Mhdr,
    payload: Payload,
    mic: ?[4]u8,
};

/// 255 bytes. The codec uses this as a ceiling independent of data rate.
pub const max_phy_payload_bytes: usize = 255;
const envelope_bytes = 5;
const data_min_bytes = 12;

fn checkSize(max: usize, length: usize) ?Error {
    if (length > max) return .{ .too_large = .{ .length = length, .max = max } };
    return null;
}

fn dataSize(comptime Flags: type, d: Data(Flags)) usize {
    return data_min_bytes + @as(usize, d.fhdr.fctrl.fopts_len) + @intFromBool(d.fport != null) + d.frm_payload.len;
}

/// Derives the MHDR and validates the frame size, fixed-length fields and
/// numeric ranges. Requires `mic` for every payload except JoinAccept.
pub fn make(mic: ?[]const u8, payload: Payload) Result(PhyPayload, Error) {
    const R = PhyPayload;
    if (payload == .join_accept) {
        if (mic != null) return malformed(R, "JoinAccept includes its MIC in ciphertext");
    } else if (mic == null or mic.?.len != 4) return malformed(R, "MIC must contain four bytes");
    const size_error: ?Error = switch (payload) {
        // Range checks on DevNonce, NetID and RJcount are enforced by the field types.
        .join_request, .rejoin_request => null,
        .join_accept => |encrypted| blk: {
            const length = 1 + encrypted.len;
            break :blk if (length == 17 or length == 33) null else .{ .invalid_length = length };
        },
        .unconfirmed_data_up, .confirmed_data_up => |d| checkSize(max_phy_payload_bytes, dataSize(UplinkFlags, d)),
        .unconfirmed_data_down, .confirmed_data_down => |d| checkSize(max_phy_payload_bytes, dataSize(DownlinkFlags, d)),
        .proprietary => |body| checkSize(max_phy_payload_bytes, envelope_bytes + body.len),
    };
    if (size_error) |e| return .{ .err = e };
    return .{ .ok = .{
        .mhdr = .{ .mtype = payload.mtype(), .major = .r1 },
        .payload = payload,
        .mic = if (mic) |m| m[0..4].* else null,
    } };
}

fn minimum(available: usize, needed: usize) ?Error {
    if (available < needed) return .{ .truncated = .{ .needed = needed, .available = available } };
    return null;
}

fn exact(available: usize, needed: usize) ?Error {
    if (minimum(available, needed)) |e| return e;
    if (available != needed) return .{ .invalid_length = available };
    return null;
}

fn uplinkFlags(byte: u8) UplinkFlags {
    return .{ .adr = byte & 0x80 != 0, .adr_ack_req = byte & 0x40 != 0, .ack = byte & 0x20 != 0, .class_b = byte & 0x10 != 0 };
}

fn downlinkFlags(byte: u8) DownlinkFlags {
    return .{ .adr = byte & 0x80 != 0, .ack = byte & 0x20 != 0, .f_pending = byte & 0x10 != 0 };
}

fn le(comptime T: type, raw: []const u8, offset: usize) T {
    return std.mem.readInt(T, raw[offset..][0..@divExact(@bitSizeOf(T), 8)], .little);
}

fn decodeData(comptime Flags: type, raw: []const u8, flags: fn (u8) Flags) Result(Data(Flags), Error) {
    const available = raw.len;
    if (minimum(available, data_min_bytes)) |e| return .{ .err = e };
    const control = raw[5];
    const fopts_len: usize = control & 0x0f;
    if (minimum(available, data_min_bytes + fopts_len)) |e| return .{ .err = e };
    const payload_offset = 8 + fopts_len;
    const mic_offset = available - 4;
    var fport: ?i64 = null;
    var frm_payload: []const u8 = "";
    if (payload_offset != mic_offset) {
        fport = raw[payload_offset];
        frm_payload = raw[payload_offset + 1 .. mic_offset];
    }
    return data(Flags, flags(control), le(u32, raw, 1), le(u16, raw, 6), raw[8 .. 8 + fopts_len], fport, frm_payload);
}

/// LoRaWAN 1.1 figures 46 and 47. The subtype selects the identifier width.
fn decodeRejoin(raw: []const u8) Result(RejoinRequest, Error) {
    const available = raw.len;
    if (minimum(available, 2)) |e| return .{ .err = e };
    switch (raw[1]) {
        0, 2 => |subtype| {
            if (exact(available, 19)) |e| return .{ .err = e };
            const rejoin: RejoinNet = .{ .net_id = le(u24, raw, 2), .dev_eui = le(u64, raw, 5), .rj_count0 = le(u16, raw, 13) };
            return .{ .ok = if (subtype == 0) .{ .type0 = rejoin } else .{ .type2 = rejoin } };
        },
        1 => {
            if (exact(available, 24)) |e| return .{ .err = e };
            return .{ .ok = .{ .type1 = .{ .join_eui = le(u64, raw, 2), .dev_eui = le(u64, raw, 10), .rj_count1 = le(u16, raw, 18) } } };
        },
        else => return malformed(RejoinRequest, "unknown RejoinRequest type"),
    }
}

/// Checks the size before parsing, using the smaller of `max_size` (if
/// supplied) and `max_phy_payload_bytes`. Never fails on untrusted input
/// other than through the result. Ignores reserved MHDR bits and downlink
/// FCtrl bit 6 on reception. A shortened variable-length frame can still be
/// structurally valid.
pub fn decode(max_size: ?usize, raw: []const u8) Result(PhyPayload, Error) {
    const available = raw.len;
    if (checkSize(@min(max_size orelse max_phy_payload_bytes, max_phy_payload_bytes), available)) |e| return .{ .err = e };
    if (minimum(available, 1)) |e| return .{ .err = e };
    const header = raw[0];
    const major = header & 0x03;
    if (major != 0) return .{ .err = .{ .unsupported_major = major } };
    const mtype: MType = @fromBackingInt(@intCast(header >> 5));
    switch (mtype) {
        .join_request => {
            if (exact(available, 23)) |e| return .{ .err = e };
            return withMic(raw, .{ .join_request = .{ .join_eui = le(u64, raw, 1), .dev_eui = le(u64, raw, 9), .dev_nonce = le(u16, raw, 17) } });
        },
        .join_accept => {
            if (minimum(available, 17)) |e| return .{ .err = e };
            if (available != 17 and available != 33) return .{ .err = .{ .invalid_length = available } };
            return make(null, .{ .join_accept = raw[1..] });
        },
        .rejoin_request => switch (decodeRejoin(raw)) {
            .ok => |rejoin| return withMic(raw, .{ .rejoin_request = rejoin }),
            .err => |e| return .{ .err = e },
        },
        inline .unconfirmed_data_up, .confirmed_data_up => |kind| switch (decodeData(UplinkFlags, raw, uplinkFlags)) {
            .ok => |d| return withMic(raw, @unionInit(Payload, @tagName(kind), d)),
            .err => |e| return .{ .err = e },
        },
        inline .unconfirmed_data_down, .confirmed_data_down => |kind| switch (decodeData(DownlinkFlags, raw, downlinkFlags)) {
            .ok => |d| return withMic(raw, @unionInit(Payload, @tagName(kind), d)),
            .err => |e| return .{ .err = e },
        },
        .proprietary => {
            if (minimum(available, envelope_bytes)) |e| return .{ .err = e };
            return withMic(raw, .{ .proprietary = raw[1 .. available - 4] });
        },
    }
}

fn withMic(raw: []const u8, payload: Payload) Result(PhyPayload, Error) {
    return make(raw[raw.len - 4 ..], payload);
}

const Cursor = struct {
    out: []u8,
    len: usize = 0,

    fn byte(self: *Cursor, value: u8) void {
        self.out[self.len] = value;
        self.len += 1;
    }
    fn bytes(self: *Cursor, value: []const u8) void {
        @memcpy(self.out[self.len..][0..value.len], value);
        self.len += value.len;
    }
    fn int(self: *Cursor, comptime T: type, value: T) void {
        std.mem.writeInt(T, self.out[self.len..][0..@divExact(@bitSizeOf(T), 8)], value, .little);
        self.len += @divExact(@bitSizeOf(T), 8);
    }
};

fn encodeUplinkFlags(flags: UplinkFlags) u8 {
    return @as(u8, if (flags.adr) 0x80 else 0) | @as(u8, if (flags.adr_ack_req) 0x40 else 0) |
        @as(u8, if (flags.ack) 0x20 else 0) | @as(u8, if (flags.class_b) 0x10 else 0);
}

fn encodeDownlinkFlags(flags: DownlinkFlags) u8 {
    return @as(u8, if (flags.adr) 0x80 else 0) | @as(u8, if (flags.ack) 0x20 else 0) | @as(u8, if (flags.f_pending) 0x10 else 0);
}

fn encodeData(cursor: *Cursor, comptime Flags: type, d: Data(Flags), encode_flags: fn (Flags) u8) void {
    cursor.int(u32, d.fhdr.dev_addr);
    cursor.byte(encode_flags(d.fhdr.fctrl.flags) | d.fhdr.fctrl.fopts_len);
    cursor.int(u16, d.fhdr.fcnt16);
    cursor.bytes(d.fhdr.fopts);
    if (d.fport) |port| cursor.byte(port);
    cursor.bytes(d.frm_payload);
}

/// Writes reserved bits as zero. Construction and decoding validate all
/// invariants, so encoding needs no error result. Returns the written prefix
/// of `out`.
pub fn encode(packet: PhyPayload, out: *[max_phy_payload_bytes]u8) []u8 {
    var cursor: Cursor = .{ .out = out };
    cursor.byte(@as(u8, mtypeToInt(packet.mhdr.mtype)) << 5);
    switch (packet.payload) {
        .join_request => |join| {
            cursor.int(u64, join.join_eui);
            cursor.int(u64, join.dev_eui);
            cursor.int(u16, join.dev_nonce);
        },
        .join_accept, .proprietary => |opaque_bytes| cursor.bytes(opaque_bytes),
        .rejoin_request => |rejoin| switch (rejoin) {
            .type0, .type2 => |net| {
                cursor.byte(if (rejoin == .type0) 0 else 2);
                cursor.int(u24, net.net_id);
                cursor.int(u64, net.dev_eui);
                cursor.int(u16, net.rj_count0);
            },
            .type1 => |join| {
                cursor.byte(1);
                cursor.int(u64, join.join_eui);
                cursor.int(u64, join.dev_eui);
                cursor.int(u16, join.rj_count1);
            },
        },
        .unconfirmed_data_up, .confirmed_data_up => |d| encodeData(&cursor, UplinkFlags, d, encodeUplinkFlags),
        .unconfirmed_data_down, .confirmed_data_down => |d| encodeData(&cursor, DownlinkFlags, d, encodeDownlinkFlags),
    }
    if (packet.mic) |mic| cursor.bytes(&mic);
    return out[0..cursor.len];
}

// PORT STATUS
// source: lib/lorawan_codec/phy_payload.ml (+ .mli)
// todos: 0    confidence: high
// note: borrowed slices instead of copied strings; encode into a caller buffer

// Port of test/lorawan_codec/phy_payload_test.ml.
const equal = @import("compat").equal.eql;
const P = @import("../codec.zig").PhyPayload;
const sample_mic = hex("DE AD BE EF");
const Vector = struct { label: []const u8, mtype: i64, built: @import("compat").Result(P.PhyPayload, P.Error), raw: []const u8 };
const sample_ciphertext = "abcdefghijklmnop";

fn hex(comptime literal: []const u8) *const [hexLen(literal)]u8 {
    const out = comptime blk: {
        var digits: [literal.len]u8 = undefined;
        var n: usize = 0;
        for (literal) |c| if (c != ' ') {
            digits[n] = c;
            n += 1;
        };
        var bytes: [n / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, digits[0..n]) catch unreachable;
        break :blk bytes;
    };
    return &out;
}

fn hexLen(comptime literal: []const u8) usize {
    var n: usize = 0;
    for (literal) |c| if (c != ' ') {
        n += 1;
    };
    return n / 2;
}

const sample_join_eui: u64 = 0x0102030405060708;
const sample_dev_eui: u64 = 0x8899aabbccddeeff;
const sample_dev_addr: u32 = 0x89abcdef;

const up: P.UplinkFlags = .{ .adr = true, .adr_ack_req = true, .ack = false, .class_b = true };
const down: P.DownlinkFlags = .{ .adr = false, .ack = true, .f_pending = true };

fn buildData(comptime Flags: type, flags: Flags, fopts: []const u8, fport: ?i64, frm_payload: []const u8) @import("compat").Result(P.Data(Flags), P.Error) {
    return P.data(Flags, flags, sample_dev_addr, 0xabcd, fopts, fport, frm_payload);
}

const sample_join_request: P.Payload = .{ .join_request = .{ .join_eui = sample_join_eui, .dev_eui = sample_dev_eui, .dev_nonce = 0x1234 } };
const rejoin_net: P.RejoinNet = .{ .net_id = 0x123456, .dev_eui = sample_dev_eui, .rj_count0 = 0xfedc };
const rejoin_join: P.RejoinJoin = .{ .join_eui = sample_join_eui, .dev_eui = sample_dev_eui, .rj_count1 = 0x1234 };

fn vectors() [11]Vector {
    const up_data = buildData(P.UplinkFlags, up, hex("02 03"), 1, hex("AB CD")).ok;
    const down_data = buildData(P.DownlinkFlags, down, hex("06"), null, "").ok;
    const empty = buildData(P.UplinkFlags, up, "", null, "").ok;
    const port_zero = buildData(P.DownlinkFlags, down, "", 0, hex("AB")).ok;
    // Golden wire bytes assembled from LoRa Alliance TS001-1.0.4 section 2,
    // tables 3–8 and 53–54. Ciphertext and MIC octets are arbitrary fixtures.
    return .{
        .{ .label = "JoinRequest", .mtype = 0, .built = P.make(sample_mic, sample_join_request), .raw = hex("00 0807060504030201 FFEEDDCCBBAA9988 3412 DEADBEEF") },
        .{ .label = "short JoinAccept", .mtype = 1, .built = P.make(null, .{ .join_accept = sample_ciphertext }), .raw = "\x20" ++ sample_ciphertext },
        .{ .label = "long JoinAccept", .mtype = 1, .built = P.make(null, .{ .join_accept = sample_ciphertext ++ sample_ciphertext }), .raw = "\x20" ++ sample_ciphertext ++ sample_ciphertext },
        .{ .label = "unconfirmed uplink", .mtype = 2, .built = P.make(sample_mic, .{ .unconfirmed_data_up = up_data }), .raw = hex("40 EFCDAB89 D2 CDAB 0203 01 ABCD DEADBEEF") },
        .{ .label = "unconfirmed downlink", .mtype = 3, .built = P.make(sample_mic, .{ .unconfirmed_data_down = down_data }), .raw = hex("60 EFCDAB89 31 CDAB 06 DEADBEEF") },
        .{ .label = "confirmed uplink", .mtype = 4, .built = P.make(sample_mic, .{ .confirmed_data_up = empty }), .raw = hex("80 EFCDAB89 D0 CDAB DEADBEEF") },
        .{ .label = "confirmed downlink", .mtype = 5, .built = P.make(sample_mic, .{ .confirmed_data_down = port_zero }), .raw = hex("A0 EFCDAB89 30 CDAB 00 AB DEADBEEF") },
        // LoRa Alliance LoRaWAN 1.1 section 4.2.1 and figures 46–47.
        .{ .label = "RejoinRequest type 0", .mtype = 6, .built = P.make(sample_mic, .{ .rejoin_request = .{ .type0 = rejoin_net } }), .raw = hex("C0 00 563412 FFEEDDCCBBAA9988 DCFE DEADBEEF") },
        .{ .label = "RejoinRequest type 1", .mtype = 6, .built = P.make(sample_mic, .{ .rejoin_request = .{ .type1 = rejoin_join } }), .raw = hex("C0 01 0807060504030201 FFEEDDCCBBAA9988 3412 DEADBEEF") },
        .{ .label = "RejoinRequest type 2", .mtype = 6, .built = P.make(sample_mic, .{ .rejoin_request = .{ .type2 = rejoin_net } }), .raw = hex("C0 02 563412 FFEEDDCCBBAA9988 DCFE DEADBEEF") },
        // Proprietary envelope follows TS001-1.0.4 section 4, table 1 and
        // section 4.2.1. The body is uninterpreted fixture data.
        .{ .label = "Proprietary", .mtype = 7, .built = P.make(sample_mic, .{ .proprietary = hex("11 22") }), .raw = hex("E0 1122 DEADBEEF") },
    };
}

fn checkPrefix(label: []const u8, kind: P.MType, raw: []const u8, length: usize) !void {
    const prefix = raw[0..length];
    // A prefix can still have a valid wire shape when the frame carries no
    // outer length that distinguishes it.
    const valid_prefix =
        if (std.mem.eql(u8, label, "long JoinAccept")) length == 17 else if (std.mem.eql(u8, label, "unconfirmed uplink")) length >= 14 else if (std.mem.eql(u8, label, "confirmed downlink")) length >= 12 else if (std.mem.eql(u8, label, "Proprietary")) length >= 5 else false;
    switch (P.decode(null, prefix)) {
        .ok => |packet| {
            try std.testing.expect(valid_prefix);
            try std.testing.expectEqual(kind, packet.mhdr.mtype);
            var out: [P.max_phy_payload_bytes]u8 = undefined;
            try std.testing.expectEqualSlices(u8, prefix, P.encode(packet, &out));
        },
        .err => |e| switch (e) {
            .truncated => |t| try std.testing.expect(!valid_prefix and t.available == length and t.needed > t.available),
            .invalid_length => |available| {
                try std.testing.expectEqualStrings("long JoinAccept", label);
                try std.testing.expect(available == length and length > 17);
            },
            else => return error.UnexpectedPrefixError,
        },
    }
}

test "test_vectors" {
    for (vectors()) |v| {
        errdefer std.debug.print("vector: {s}\n", .{v.label});
        const expected = v.built.ok;
        const actual = P.decode(null, v.raw).ok;
        const kind = P.mtypeOfInt(v.mtype).ok;
        try std.testing.expect(equal(actual.mhdr, P.Mhdr{ .mtype = kind, .major = .r1 }));
        try std.testing.expect(equal(actual, expected));
        var out: [P.max_phy_payload_bytes]u8 = undefined;
        try std.testing.expectEqualSlices(u8, v.raw, P.encode(expected, &out));
        for (0..v.raw.len) |length| {
            errdefer std.debug.print("prefix length {d}\n", .{length});
            try checkPrefix(v.label, kind, v.raw, length);
        }
    }
    const joined = P.decode(null, hex("00 0807060504030201 FFEEDDCCBBAA9988 3412 DEADBEEF")).ok;
    var text: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0102030405060708", try std.fmt.bufPrint(&text, "{x:0>16}", .{joined.payload.join_request.join_eui}));
    try std.testing.expectEqualStrings("8899aabbccddeeff", try std.fmt.bufPrint(&text, "{x:0>16}", .{joined.payload.join_request.dev_eui}));
    const packet = P.decode(null, hex("80 EFCDAB89 D0 CDAB DEADBEEF")).ok;
    try std.testing.expectEqualStrings("89abcdef", try std.fmt.bufPrint(&text, "{x:0>8}", .{packet.payload.confirmed_data_up.fhdr.dev_addr}));
}

fn isMalformed(result: anytype) bool {
    return result == .err and result.err == .malformed;
}

fn expectErr(expected: P.Error, result: @import("compat").Result(P.PhyPayload, P.Error)) !void {
    try std.testing.expect(result == .err);
    try std.testing.expect(equal(expected, result.err));
}

test "test_validation" {
    var join_buf: [P.max_phy_payload_bytes]u8 = undefined;
    const join_wire = P.encode(P.make(sample_mic, sample_join_request).ok, &join_buf);
    var scratch: [64]u8 = undefined;
    @memcpy(scratch[0..23], join_wire);
    scratch[23] = 'x';
    try expectErr(.{ .invalid_length = 24 }, P.decode(null, scratch[0..24]));
    try expectErr(.{ .invalid_length = 18 }, P.decode(null, "\x20" ++ rep(17)));
    try expectErr(.{ .invalid_length = 20 }, P.decode(null, hex("C0 02 563412 FFEEDDCCBBAA9988 DCFE DEADBEEF 00")));
    try std.testing.expect(isMalformed(P.decode(null, hex("C0 03"))));
    try expectErr(.{ .truncated = .{ .needed = 27, .available = 12 } }, P.decode(null, hex("40 EFCDAB89 DF CDAB DEADBEEF")));
    try std.testing.expect(isMalformed(P.decode(null, hex("40 EFCDAB89 D1 CDAB 02 00 11 DEADBEEF"))));
    for (1..4) |version| {
        const raw = [1]u8{@intCast(version)};
        try expectErr(.{ .unsupported_major = @intCast(version) }, P.decode(null, &raw));
    }
    const bad_mtype = P.mtypeOfInt(8);
    try std.testing.expectEqual(@as(i64, 8), bad_mtype.err.invalid_mtype);
    const zeros: [256]u8 = @splat(0);
    try expectErr(.{ .too_large = .{ .length = 256, .max = 255 } }, P.decode(null, &zeros));
    try expectErr(.{ .too_large = .{ .length = 23, .max = 22 } }, P.decode(22, join_wire));
    try std.testing.expect(equal(P.decode(23, join_wire), P.make(sample_mic, sample_join_request)));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, "", null, "x")));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, rep(16), null, "")));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, "x", 0, "")));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, "", 256, "")));
    try std.testing.expect(isMalformed(P.data(P.DownlinkFlags, down, sample_dev_addr, 65536, "", null, "")));
    try std.testing.expect(isMalformed(P.make("abc", sample_join_request)));
    try std.testing.expect(isMalformed(P.make(null, sample_join_request)));
    try std.testing.expect(isMalformed(P.make(sample_mic, .{ .join_accept = rep(16) })));
    const max_data = buildData(P.UplinkFlags, up, rep(15), 255, rep(227)).ok;
    try std.testing.expectEqual(@as(u4, 15), max_data.fhdr.fctrl.fopts_len);
    const max_packet = P.make(sample_mic, .{ .confirmed_data_up = max_data }).ok;
    var wire_buf: [P.max_phy_payload_bytes]u8 = undefined;
    const wire = P.encode(max_packet, &wire_buf);
    try std.testing.expectEqual(@as(usize, 255), wire.len);
    try std.testing.expect(equal(P.decode(null, wire).ok, max_packet));
    const with_rfu = hex("7C EFCDAB89 71 CDAB 06 DEADBEEF");
    const canonical = hex("60 EFCDAB89 31 CDAB 06 DEADBEEF");
    try std.testing.expect(equal(P.decode(null, with_rfu), P.decode(null, canonical)));
    var rfu_buf: [P.max_phy_payload_bytes]u8 = undefined;
    try std.testing.expectEqualSlices(u8, canonical, P.encode(P.decode(null, with_rfu).ok, &rfu_buf));
}

test "test_random" {
    // Property kept, generator differs from OCaml's Random (semantic-gotchas.md).
    const seed = 0x10410;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var raw: [300]u8 = undefined;
    var out: [P.max_phy_payload_bytes]u8 = undefined;
    for (0..25_000) |trial| {
        const length = rng.uintLessThan(usize, 300);
        rng.bytes(raw[0..length]);
        switch (P.decode(null, raw[0..length])) {
            .err => {},
            .ok => |packet| {
                errdefer std.debug.print("seed {x}, trial {d}, length {d}\n", .{ seed, trial, length });
                const wire = P.encode(packet, &out);
                try std.testing.expect(equal(P.decode(null, wire), .{ .ok = packet }));
            },
        }
    }
}

fn rep(comptime n: usize) *const [n]u8 {
    const bytes: [n]u8 = comptime @splat('x');
    return &bytes;
}
