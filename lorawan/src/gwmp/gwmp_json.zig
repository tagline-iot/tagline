//! Typed GWMP (Semtech UDP) JSON payloads.
//!
//! Port of lib/lorawan/gwmp_json.ml. Pure codec for the JSON carried by
//! `gwmp` packets: `rxpk`/`stat` in PUSH_DATA, `txpk` in PULL_RESP and
//! `txpk_ack` in TX_ACK.
//!
//! Decoding:
//! - checks the payload against `Gwmp.max_json_bytes` before parsing;
//! - returns a typed `Error` instead of failing;
//! - ignores unknown fields, so newer forwarders keep working;
//! - treats a JSON `null` like an absent field;
//! - accepts a JSON integer where a float is expected (`"freq":868`);
//! - reads `data` as standard base64, padded or not, and checks `size`
//!   against the decoded length.
//!
//! Integers hold OCaml's 63-bit `int` range (larger literals are rejected as
//! out of range). The `PHYPayload` in `data` is not decoded. Decoded values
//! and error strings live in the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Result = @import("compat").Result;
const yojson = @import("compat").yojson;
const fmt = @import("compat").fmt;
const Gwmp = @import("gwmp.zig");
const Value = yojson.Value;
const Member = Value.Member;

// ---------------------------------------------------------------- errors

pub const Error = union(enum) {
    /// Longer than `Gwmp.max_json_bytes`; not parsed.
    payload_too_large: struct { length: usize },
    /// The JSON reader rejected the text.
    invalid_json: []const u8,
    /// `field` is a path such as `"rxpk[0].freq"`; the root is `"$"`.
    wrong_type: struct { field: []const u8, expected: []const u8 },
    /// A required field is absent (or `null`).
    missing_field: []const u8,
    /// Right JSON type, unacceptable value (unknown `modu`, bad `datr`,
    /// out-of-range integer, ...).
    invalid_value: struct { field: []const u8, reason: []const u8 },
    bad_base64: struct { field: []const u8, reason: []const u8 },
    /// `size` differs from the length of the decoded `data`.
    size_mismatch: struct { field: []const u8, size: i64, decoded: usize },

    /// `error_to_string`.
    pub fn format(self: Error, w: *Writer) Writer.Error!void {
        switch (self) {
            .payload_too_large => |e| try w.print("JSON payload too large: {d} bytes (max {d})", .{ e.length, Gwmp.max_json_bytes }),
            .invalid_json => |m| try w.print("invalid JSON: {s}", .{m}),
            .wrong_type => |e| try w.print("{s}: expected {s}", .{ e.field, e.expected }),
            .missing_field => |f| try w.print("{s}: missing required field", .{f}),
            .invalid_value => |e| try w.print("{s}: {s}", .{ e.field, e.reason }),
            .bad_base64 => |e| try w.print("{s}: invalid base64: {s}", .{ e.field, e.reason }),
            .size_mismatch => |e| try w.print("{s}: size {d} does not match {d} decoded bytes", .{ e.field, e.size, e.decoded }),
        }
    }
};

// ---------------------------------------------------------------- radio parameters

pub const SpreadingFactor = enum(u8) { sf7 = 7, sf8 = 8, sf9 = 9, sf10 = 10, sf11 = 11, sf12 = 12 };
/// kHz.
pub const Bandwidth = enum(u16) { bw125 = 125, bw250 = 250, bw500 = 500 };

/// Wire form `"SF7BW125"` ... `"SF12BW500"`.
pub const LoraDataRate = struct {
    spreading_factor: SpreadingFactor,
    bandwidth: Bandwidth,

    /// `lora_data_rate_to_string`.
    pub fn format(self: LoraDataRate, w: *Writer) Writer.Error!void {
        try w.print("SF{d}BW{d}", .{ @backingInt(self.spreading_factor), @backingInt(self.bandwidth) });
    }

    /// `lora_data_rate_of_string`.
    pub fn parse(s: []const u8) ?LoraDataRate {
        const n = s.len;
        if (n < 6 or !std.mem.eql(u8, s[0..2], "SF")) return null;
        const i = std.mem.indexOfScalarPos(u8, s, 2, 'B') orelse return null;
        if (i + 1 >= n or s[i + 1] != 'W') return null;
        const sf: SpreadingFactor = sf: {
            const table = [_]struct { []const u8, SpreadingFactor }{ .{ "7", .sf7 }, .{ "8", .sf8 }, .{ "9", .sf9 }, .{ "10", .sf10 }, .{ "11", .sf11 }, .{ "12", .sf12 } };
            for (table) |e| if (std.mem.eql(u8, s[2..i], e[0])) break :sf e[1];
            return null;
        };
        const bw: Bandwidth = bw: {
            const table = [_]struct { []const u8, Bandwidth }{ .{ "125", .bw125 }, .{ "250", .bw250 }, .{ "500", .bw500 } };
            for (table) |e| if (std.mem.eql(u8, s[i + 2 ..], e[0])) break :bw e[1];
            return null;
        };
        return .{ .spreading_factor = sf, .bandwidth = bw };
    }
};

/// LoRa ECC coding rate; wire form `"4/5"` ... `"4/8"`.
pub const CodingRate = enum {
    cr4_5,
    cr4_6,
    cr4_7,
    cr4_8,

    const names = [_][]const u8{ "4/5", "4/6", "4/7", "4/8" };

    pub fn toString(self: CodingRate) []const u8 {
        return names[@backingInt(self)];
    }

    fn parse(s: []const u8) ?CodingRate {
        for (names, 0..) |name, i| if (std.mem.eql(u8, s, name)) return @fromBackingInt(@intCast(i));
        return null;
    }
};

// ---------------------------------------------------------------- PUSH_DATA types

pub const CrcStatus = enum {
    /// `stat` = 1
    crc_ok,
    /// `stat` = -1
    crc_bad,
    /// `stat` = 0
    no_crc,
};

pub const RxModulation = union(enum) {
    /// `modu` = `"LORA"`; `datr`, `codr` and `lsnr` are required. `lsnr` is
    /// the SNR in dB.
    rx_lora: struct { data_rate: LoraDataRate, coding_rate: CodingRate, lsnr: f64 },
    /// `modu` = `"FSK"`; `datr` in bit/s; `codr` and `lsnr` are ignored.
    rx_fsk: struct { bitrate: i64 },
};

pub const Rxpk = struct {
    /// UTC time as sent; not parsed.
    time: ?[]const u8,
    /// GPS time, ms since the GPS epoch.
    tmms: ?i64,
    /// Concentrator counter, µs, uint32.
    tmst: i64,
    /// MHz.
    freq: f64,
    /// IF channel.
    chan: i64,
    /// RF chain.
    rfch: i64,
    stat: CrcStatus,
    modulation: RxModulation,
    /// dBm.
    rssi: i64,
    /// Raw `PHYPayload` bytes; `size` = `data.len`.
    data: []const u8,
};

/// Gateway status. Every field is optional.
pub const Stat = struct {
    /// As sent; not parsed.
    time: ?[]const u8 = null,
    /// Degrees.
    lati: ?f64 = null,
    /// Degrees.
    long: ?f64 = null,
    /// Metres.
    alti: ?i64 = null,
    /// Packets received.
    rxnb: ?i64 = null,
    /// Packets received with a valid CRC.
    rxok: ?i64 = null,
    /// Packets forwarded.
    rxfw: ?i64 = null,
    /// Upstream datagrams acknowledged, percent.
    ackr: ?f64 = null,
    /// Downlink datagrams received.
    dwnb: ?i64 = null,
    /// Packets emitted.
    txnb: ?i64 = null,
};

pub const PushData = struct {
    /// Empty when the key is absent.
    rxpk: []const Rxpk,
    stat: ?Stat,
};

// ---------------------------------------------------------------- PULL_RESP types

/// Exactly one way to schedule the transmission.
pub const TxTiming = union(enum) {
    /// `imme` = true
    immediate,
    /// Concentrator counter, µs, uint32.
    tmst: i64,
    /// GPS time, ms.
    tmms: i64,
};

pub const TxModulation = union(enum) {
    tx_lora: struct { data_rate: LoraDataRate, coding_rate: CodingRate },
    /// `datr` in bit/s; frequency deviation in Hz.
    tx_fsk: struct { bitrate: i64, fdev: i64 },
};

/// A validated downlink. Build it with `txpk`; `size` is always computed
/// from `data`. (OCaml makes the record private; here the fields are
/// public, but only `txpk`'s result is guaranteed to encode.)
pub const Txpk = struct {
    timing: TxTiming,
    /// MHz.
    freq: f64,
    rfch: i64,
    /// TX power, dBm.
    powe: ?i64,
    modulation: TxModulation,
    /// LoRa polarity inversion.
    ipol: ?bool,
    /// Preamble length.
    prea: ?i64,
    /// Raw `PHYPayload`; `size` is its length.
    data: []const u8,
    /// Disable the physical-layer CRC.
    ncrc: ?bool,

    pub fn eql(a: Txpk, b: Txpk) bool {
        return std.meta.eql(a.timing, b.timing) and a.freq == b.freq and a.rfch == b.rfch and a.powe == b.powe and
            std.meta.eql(a.modulation, b.modulation) and a.ipol == b.ipol and a.prea == b.prea and
            std.mem.eql(u8, a.data, b.data) and a.ncrc == b.ncrc;
    }
};

/// 255: the largest `PHYPayload` a concentrator can send.
pub const max_txpk_data_bytes = 255;

// ---------------------------------------------------------------- TX_ACK type

pub const TxAck = union(enum) {
    /// `"NONE"`, or an empty payload.
    no_error,
    too_late,
    too_early,
    collision_packet,
    collision_beacon,
    tx_freq,
    tx_power,
    gps_unlocked,
    /// Any other value, kept as sent.
    other: []const u8,

    const names = [_]struct { []const u8, TxAck }{
        .{ "NONE", .no_error },                     .{ "TOO_LATE", .too_late },                 .{ "TOO_EARLY", .too_early },
        .{ "COLLISION_PACKET", .collision_packet }, .{ "COLLISION_BEACON", .collision_beacon }, .{ "TX_FREQ", .tx_freq },
        .{ "TX_POWER", .tx_power },                 .{ "GPS_UNLOCKED", .gps_unlocked },
    };

    /// The wire value, for example `"TOO_LATE"`.
    pub fn toString(self: TxAck) []const u8 {
        if (self == .other) return self.other;
        for (names) |n| if (std.meta.activeTag(n[1]) == std.meta.activeTag(self)) return n[0];
        unreachable;
    }

    /// Inverse of `toString`; unknown values become `other` (borrowing `s`).
    pub fn ofString(s: []const u8) TxAck {
        for (names) |n| if (std.mem.eql(u8, s, n[0])) return n[1];
        return .{ .other = s };
    }

    pub fn eql(a: TxAck, b: TxAck) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return a != .other or std.mem.eql(u8, a.other, b.other);
    }
};

// ---------------------------------------------------------------- decoding helpers

/// A field path, materialised only for errors: `key` null means `parent`
/// itself; a `"$"` parent is dropped.
const Field = struct {
    parent: []const u8,
    key: ?[]const u8 = null,
};

const Fail = error{Decode} || Allocator.Error;

const D = struct {
    arena: Allocator,
    err: Error = undefined,

    fn path(d: *D, f: Field) Allocator.Error![]const u8 {
        const key = f.key orelse return f.parent;
        if (std.mem.eql(u8, f.parent, "$")) return key;
        return std.fmt.allocPrint(d.arena, "{s}.{s}", .{ f.parent, key });
    }

    fn fail(d: *D, e: Error) Fail {
        d.err = e;
        return error.Decode;
    }

    fn wrong(d: *D, f: Field, expected: []const u8) Fail {
        return d.fail(.{ .wrong_type = .{ .field = try d.path(f), .expected = expected } });
    }

    fn invalid(d: *D, f: Field, comptime format: []const u8, args: anytype) Fail {
        return d.fail(.{ .invalid_value = .{ .field = try d.path(f), .reason = try std.fmt.allocPrint(d.arena, format, args) } });
    }

    /// `Printf "%S"` of `s`, for reasons.
    fn quoted(d: *D, s: []const u8) Allocator.Error![]const u8 {
        var out: Writer.Allocating = .init(d.arena);
        fmt.writeEscapedString(&out.writer, s) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn parse(d: *D, s: []const u8) Fail!Value {
        if (s.len > Gwmp.max_json_bytes) return d.fail(.{ .payload_too_large = .{ .length = s.len } });
        return yojson.fromString(d.arena, s) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return d.fail(.{ .invalid_json = "syntax error" }),
        };
    }

    fn object(d: *D, f: Field, j: Value) Fail![]const Member {
        return if (j == .assoc) j.assoc else d.wrong(f, "object");
    }

    fn int(d: *D, f: Field, j: Value) Fail!i64 {
        return switch (j) {
            .int => |n| n,
            .intlit => d.invalid(f, "integer out of range", .{}),
            else => d.wrong(f, "integer"),
        };
    }

    fn float(d: *D, f: Field, j: Value) Fail!f64 {
        return switch (j) {
            .float => |x| x,
            .int => |n| @floatFromInt(n),
            .intlit => |s| std.fmt.parseFloat(f64, s) catch d.wrong(f, "number"),
            else => d.wrong(f, "number"),
        };
    }

    fn string(d: *D, f: Field, j: Value) Fail![]const u8 {
        return if (j == .string) j.string else d.wrong(f, "string");
    }

    fn boolean(d: *D, f: Field, j: Value) Fail!bool {
        return if (j == .bool) j.bool else d.wrong(f, "boolean");
    }

    fn list(d: *D, f: Field, j: Value) Fail![]const Value {
        return if (j == .list) j.list else d.wrong(f, "array");
    }

    fn checkRange(d: *D, lo: i64, hi: i64, f: Field, n: i64) Fail!i64 {
        if (n < lo or n > hi) return d.invalid(f, "{d} is not in {d}..{d}", .{ n, lo, hi });
        return n;
    }

    fn uint32(d: *D, f: Field, j: Value) Fail!i64 {
        return d.checkRange(0, 0xFFFF_FFFF, f, try d.int(f, j));
    }

    fn nonNegative(d: *D, f: Field, j: Value) Fail!i64 {
        return d.checkRange(0, yojson.max_int, f, try d.int(f, j));
    }

    fn positiveInt(d: *D, f: Field, j: Value) Fail!i64 {
        return d.checkRange(1, yojson.max_int, f, try d.int(f, j));
    }

    const Modu = enum { lora, fsk };

    fn modu(d: *D, f: Field, j: Value) Fail!Modu {
        const s = try d.string(f, j);
        if (std.mem.eql(u8, s, "LORA")) return .lora;
        if (std.mem.eql(u8, s, "FSK")) return .fsk;
        return d.invalid(f, "unknown modulation {s}", .{try d.quoted(s)});
    }

    fn loraDatr(d: *D, f: Field, j: Value) Fail!LoraDataRate {
        const s = try d.string(f, j);
        return LoraDataRate.parse(s) orelse d.invalid(f, "{s} is not SF7..SF12 with BW125, BW250 or BW500", .{try d.quoted(s)});
    }

    fn codr(d: *D, f: Field, j: Value) Fail!CodingRate {
        const s = try d.string(f, j);
        return CodingRate.parse(s) orelse d.invalid(f, "unknown coding rate {s}", .{try d.quoted(s)});
    }

    fn crcStatus(d: *D, f: Field, j: Value) Fail!CrcStatus {
        return switch (try d.int(f, j)) {
            1 => .crc_ok,
            -1 => .crc_bad,
            0 => .no_crc,
            else => |n| d.invalid(f, "CRC status {d} is not 1, -1 or 0", .{n}),
        };
    }

    fn objectConv(d: *D, f: Field, j: Value) Fail![]const Member {
        return d.object(f, j);
    }

    /// The first occurrence wins; `null` counts as absent.
    fn find(kv: []const Member, key: []const u8) ?Value {
        for (kv) |m| if (std.mem.eql(u8, m.key, key)) return if (m.value == .null) null else m.value;
        return null;
    }

    fn ConvResult(comptime conv: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(conv)).@"fn".return_type.?).error_union.payload;
    }

    fn optional(d: *D, comptime conv: anytype, parent: []const u8, kv: []const Member, key: []const u8) Fail!?ConvResult(conv) {
        const j = find(kv, key) orelse return null;
        return try conv(d, .{ .parent = parent, .key = key }, j);
    }

    fn required(d: *D, comptime conv: anytype, parent: []const u8, kv: []const Member, key: []const u8) Fail!ConvResult(conv) {
        const f: Field = .{ .parent = parent, .key = key };
        const j = find(kv, key) orelse return d.fail(.{ .missing_field = try d.path(f) });
        return conv(d, f, j);
    }

    /// Standard alphabet, padded or not. The shape is checked first and
    /// only the unpadded body is decoded, ignoring the unused low bits of
    /// its last character (as OCaml `Base64.decode ~pad:false`).
    fn base64Data(d: *D, f: Field, s: []const u8) Fail![]const u8 {
        const n = s.len;
        const pad: usize = if (n >= 2 and std.mem.eql(u8, s[n - 2 ..], "==")) 2 else if (n >= 1 and s[n - 1] == '=') 1 else 0;
        const body = s[0 .. n - pad];
        for (body) |c| if (b64Value(c) == null) return d.badBase64(f, "invalid character");
        if (body.len % 4 == 1) return d.badBase64(f, "invalid length");
        if (pad > 0 and n % 4 != 0) return d.badBase64(f, "invalid padding");
        const out = try d.arena.alloc(u8, body.len / 4 * 3 + (body.len % 4) * 3 / 4);
        var acc: u32 = 0;
        var bits: u5 = 0;
        var o: usize = 0;
        for (body) |c| {
            acc = acc << 6 | b64Value(c).?;
            bits += 6;
            if (bits >= 8) {
                bits -= 8;
                out[o] = @truncate(acc >> bits);
                o += 1;
                acc &= (@as(u32, 1) << bits) - 1;
            }
        }
        return out;
    }

    fn badBase64(d: *D, f: Field, reason: []const u8) Fail {
        return d.fail(.{ .bad_base64 = .{ .field = try d.path(f), .reason = reason } });
    }

    /// `data` decoded, checked against the required `size`.
    fn sizedData(d: *D, parent: []const u8, kv: []const Member) Fail![]const u8 {
        const encoded = try d.required(string, parent, kv, "data");
        const size = try d.required(nonNegative, parent, kv, "size");
        const data = try d.base64Data(.{ .parent = parent, .key = "data" }, encoded);
        if (data.len != size) return d.fail(.{ .size_mismatch = .{ .field = try d.path(.{ .parent = parent, .key = "size" }), .size = size, .decoded = data.len } });
        return data;
    }

    fn rxpkItem(d: *D, field: []const u8, j: Value) Fail!Rxpk {
        const kv = try d.object(.{ .parent = field }, j);
        const time = try d.optional(string, field, kv, "time");
        const tmms = try d.optional(nonNegative, field, kv, "tmms");
        const tmst = try d.required(uint32, field, kv, "tmst");
        const freq = try d.required(float, field, kv, "freq");
        const chan = try d.required(nonNegative, field, kv, "chan");
        const rfch = try d.required(nonNegative, field, kv, "rfch");
        const stat = try d.required(crcStatus, field, kv, "stat");
        const modulation: RxModulation = switch (try d.required(modu, field, kv, "modu")) {
            .lora => .{ .rx_lora = .{
                .data_rate = try d.required(loraDatr, field, kv, "datr"),
                .coding_rate = try d.required(codr, field, kv, "codr"),
                .lsnr = try d.required(float, field, kv, "lsnr"),
            } },
            .fsk => .{ .rx_fsk = .{ .bitrate = try d.required(positiveInt, field, kv, "datr") } },
        };
        const rssi = try d.required(int, field, kv, "rssi");
        const data = try d.sizedData(field, kv);
        return .{ .time = time, .tmms = tmms, .tmst = tmst, .freq = freq, .chan = chan, .rfch = rfch, .stat = stat, .modulation = modulation, .rssi = rssi, .data = data };
    }

    fn statObject(d: *D, f: Field, j: Value) Fail!Stat {
        const field = try d.path(f);
        const kv = try d.object(f, j);
        return .{
            .time = try d.optional(string, field, kv, "time"),
            .lati = try d.optional(float, field, kv, "lati"),
            .long = try d.optional(float, field, kv, "long"),
            .alti = try d.optional(int, field, kv, "alti"),
            .rxnb = try d.optional(int, field, kv, "rxnb"),
            .rxok = try d.optional(int, field, kv, "rxok"),
            .rxfw = try d.optional(int, field, kv, "rxfw"),
            .ackr = try d.optional(float, field, kv, "ackr"),
            .dwnb = try d.optional(int, field, kv, "dwnb"),
            .txnb = try d.optional(int, field, kv, "txnb"),
        };
    }

    fn pushData(d: *D, s: []const u8) Fail!PushData {
        const kv = try d.object(.{ .parent = "$" }, try d.parse(s));
        const items = try d.optional(list, "$", kv, "rxpk") orelse &.{};
        const rxpk = try d.arena.alloc(Rxpk, items.len);
        for (items, rxpk, 0..) |item, *out, i| out.* = try d.rxpkItem(try std.fmt.allocPrint(d.arena, "rxpk[{d}]", .{i}), item);
        const stat = try d.optional(statObject, "$", kv, "stat");
        return .{ .rxpk = rxpk, .stat = stat };
    }

    fn validTxpk(d: *D, o: TxpkOptions) Fail!Txpk {
        const field = "txpk";
        switch (o.timing) {
            .immediate => {},
            .tmst => |n| _ = try d.checkRange(0, 0xFFFF_FFFF, .{ .parent = field, .key = "tmst" }, n),
            .tmms => |n| _ = try d.checkRange(0, yojson.max_int, .{ .parent = field, .key = "tmms" }, n),
        }
        if (!(std.math.isFinite(o.freq) and o.freq > 0)) return d.invalid(.{ .parent = field, .key = "freq" }, "must be a finite positive number of MHz", .{});
        _ = try d.checkRange(0, yojson.max_int, .{ .parent = field, .key = "rfch" }, o.rfch);
        if (o.prea) |p| _ = try d.checkRange(1, yojson.max_int, .{ .parent = field, .key = "prea" }, p);
        switch (o.modulation) {
            .tx_lora => {},
            .tx_fsk => |m| {
                _ = try d.checkRange(1, yojson.max_int, .{ .parent = field, .key = "datr" }, m.bitrate);
                _ = try d.checkRange(1, yojson.max_int, .{ .parent = field, .key = "fdev" }, m.fdev);
            },
        }
        _ = try d.checkRange(1, max_txpk_data_bytes, .{ .parent = field, .key = "size" }, @intCast(o.data.len));
        return .{ .timing = o.timing, .freq = o.freq, .rfch = o.rfch, .powe = o.powe, .modulation = o.modulation, .ipol = o.ipol, .prea = o.prea, .data = o.data, .ncrc = o.ncrc };
    }

    fn pullResp(d: *D, s: []const u8) Fail!Txpk {
        const root = try d.object(.{ .parent = "$" }, try d.parse(s));
        const body = try d.required(objectConv, "$", root, "txpk");
        const field = "txpk";
        const imme = try d.optional(boolean, field, body, "imme");
        const tmst = try d.optional(uint32, field, body, "tmst");
        const tmms = try d.optional(nonNegative, field, body, "tmms");
        const imme_true = imme orelse false;
        const timing: TxTiming = if (imme_true and tmst == null and tmms == null)
            .immediate
        else if (!imme_true and tmst != null and tmms == null)
            .{ .tmst = tmst.? }
        else if (!imme_true and tmst == null and tmms != null)
            .{ .tmms = tmms.? }
        else
            return d.invalid(.{ .parent = field }, "exactly one of imme, tmst and tmms must be set", .{});
        const freq = try d.required(float, field, body, "freq");
        const rfch = try d.required(int, field, body, "rfch");
        const powe = try d.optional(int, field, body, "powe");
        const modulation: TxModulation = switch (try d.required(modu, field, body, "modu")) {
            .lora => .{ .tx_lora = .{
                .data_rate = try d.required(loraDatr, field, body, "datr"),
                .coding_rate = try d.required(codr, field, body, "codr"),
            } },
            .fsk => .{ .tx_fsk = .{
                .bitrate = try d.required(int, field, body, "datr"),
                .fdev = try d.required(int, field, body, "fdev"),
            } },
        };
        const ipol = try d.optional(boolean, field, body, "ipol");
        const prea = try d.optional(int, field, body, "prea");
        const ncrc = try d.optional(boolean, field, body, "ncrc");
        const data = try d.sizedData(field, body);
        return d.validTxpk(.{ .powe = powe, .ipol = ipol, .prea = prea, .ncrc = ncrc, .timing = timing, .freq = freq, .rfch = rfch, .modulation = modulation, .data = data });
    }

    fn txAck(d: *D, s: []const u8) Fail!TxAck {
        if (s.len == 0) return .no_error;
        const root = try d.object(.{ .parent = "$" }, try d.parse(s));
        const ack = try d.required(objectConv, "$", root, "txpk_ack");
        const e = try d.optional(string, "txpk_ack", ack, "error") orelse return .no_error;
        return TxAck.ofString(e);
    }
};

fn b64Value(c: u8) ?u6 {
    return switch (c) {
        'A'...'Z' => @intCast(c - 'A'),
        'a'...'z' => @intCast(c - 'a' + 26),
        '0'...'9' => @intCast(c - '0' + 52),
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

fn run(comptime T: type, arena: Allocator, comptime f: anytype, s: anytype) Allocator.Error!Result(T, Error) {
    var d: D = .{ .arena = arena };
    const v = f(&d, s) catch |e| return switch (e) {
        error.Decode => .{ .err = d.err },
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .ok = v };
}

// ---------------------------------------------------------------- public API

/// Decodes `{"rxpk":[...],"stat":{...}}`; both keys are optional.
pub fn decodePushData(arena: Allocator, s: []const u8) Allocator.Error!Result(PushData, Error) {
    return run(PushData, arena, D.pushData, s);
}

pub const TxpkOptions = struct {
    powe: ?i64 = null,
    ipol: ?bool = null,
    prea: ?i64 = null,
    ncrc: ?bool = null,
    timing: TxTiming,
    freq: f64,
    rfch: i64,
    modulation: TxModulation,
    data: []const u8,
};

/// Validates and builds a `Txpk` (borrowing `data`). Returns
/// `invalid_value` when:
/// - `tmst` is outside `0..0xFFFFFFFF` or `tmms` is negative;
/// - `freq` is not a finite positive number;
/// - `rfch` is negative, `prea` is not positive, or the FSK `bitrate` or
///   `fdev` is not positive;
/// - `data` is empty or longer than `max_txpk_data_bytes`.
/// Error strings are allocated in `arena`.
pub fn txpk(arena: Allocator, o: TxpkOptions) Allocator.Error!Result(Txpk, Error) {
    return run(Txpk, arena, D.validTxpk, o);
}

/// `{"txpk":{...}}`, with `size` set to the length of `data` and `data` in
/// padded base64. Exactly one of `imme`, `tmst` and `tmms` is written;
/// optional fields are written only when set. `t` must come from `txpk` or
/// `decodePullResp` (a non-finite `freq` cannot be encoded).
pub fn writePullResp(w: *Writer, t: Txpk) Writer.Error!void {
    try w.writeAll("{\"txpk\":{");
    switch (t.timing) {
        .immediate => try w.writeAll("\"imme\":true"),
        .tmst => |n| try w.print("\"tmst\":{d}", .{n}),
        .tmms => |n| try w.print("\"tmms\":{d}", .{n}),
    }
    try w.writeAll(",\"freq\":");
    yojson.writeFloat(w, t.freq) catch |e| switch (e) {
        error.NonStandardFloat => unreachable, // validated by `txpk`
        error.WriteFailed => return error.WriteFailed,
    };
    try w.print(",\"rfch\":{d}", .{t.rfch});
    if (t.powe) |p| try w.print(",\"powe\":{d}", .{p});
    switch (t.modulation) {
        .tx_lora => |m| try w.print(",\"modu\":\"LORA\",\"datr\":\"{f}\",\"codr\":\"{s}\"", .{ m.data_rate, m.coding_rate.toString() }),
        .tx_fsk => |m| try w.print(",\"modu\":\"FSK\",\"datr\":{d},\"fdev\":{d}", .{ m.bitrate, m.fdev }),
    }
    if (t.ipol) |b| try w.print(",\"ipol\":{}", .{b});
    if (t.prea) |p| try w.print(",\"prea\":{d}", .{p});
    try w.print(",\"size\":{d},\"data\":\"", .{t.data.len});
    try std.base64.standard.Encoder.encodeWriter(w, t.data);
    try w.writeByte('"');
    if (t.ncrc) |b| try w.print(",\"ncrc\":{}", .{b});
    try w.writeAll("}}");
}

/// `encode_pull_resp` into owned bytes; far below `Gwmp.max_json_bytes`.
pub fn encodePullResp(gpa: Allocator, t: Txpk) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    writePullResp(&out.writer, t) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Inverse of `encodePullResp`. `size` is required. Exactly one of
/// `imme` = true, `tmst` and `tmms` must be present (`imme` = false counts
/// as absent), otherwise `invalid_value`. The `txpk` checks apply.
pub fn decodePullResp(arena: Allocator, s: []const u8) Allocator.Error!Result(Txpk, Error) {
    return run(Txpk, arena, D.pullResp, s);
}

/// Decodes `{"txpk_ack":{"error":"..."}}`. An empty payload is `no_error`,
/// and so is a `txpk_ack` object without `error` (some forwarders only send
/// warnings).
pub fn decodeTxAck(arena: Allocator, s: []const u8) Allocator.Error!Result(TxAck, Error) {
    return run(TxAck, arena, D.txAck, s);
}

// PORT STATUS
// source: lib/lorawan/gwmp_json.ml (+ .mli)
// status: complete
// divergences: decoders take an arena (results and error strings live
//   there); `Invalid_json` carries "syntax error" instead of Yojson's
//   message, and nesting deeper than `yojson.max_depth` (4096) is
//   `invalid_json` where OCaml returned `Wrong_type`; optional arguments of
//   `txpk` → `TxpkOptions`; `lora_data_rate_{to,of}_string` →
//   `LoraDataRate.format`/`parse`; `tx_ack_{to,of}_string` →
//   `TxAck.toString`/`ofString`; base64 is a local lenient decoder
//   matching `Base64.decode ~pad:false` (unused trailing bits ignored).

// Port of test/lorawan/gwmp_json_test.ml: realistic payloads, every error
// case, txpk round trips, TX_ACK values and robustness on malformed input.
const testing = std.testing;
const Override = struct { []const u8, ?[]const u8 };
const Decoder = enum { push_data, pull_resp, tx_ack };

const Arena = struct {
    state: std.heap.ArenaAllocator,
    fn init() Arena {
        return .{ .state = .init(testing.allocator) };
    }
    fn deinit(self: *Arena) void {
        self.state.deinit();
    }
    fn a(self: *Arena) Allocator {
        return self.state.allocator();
    }
};

fn okOf(comptime T: type, r: @import("compat").Result(T, Error)) !T {
    return switch (r) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected error: {f}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn b64(a: Allocator, data: []const u8) ![]u8 {
    const out = try a.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    return @constCast(std.base64.standard.Encoder.encode(out, data));
}

const payload32 = blk: {
    var p: [32]u8 = undefined;
    for (&p, 0..) |*b, i| b.* = @truncate(i * 7);
    break :blk p;
};

/// A LoRa uplink and gateway status as sent by the Semtech packet
/// forwarder, with the example's URL-safe payload replaced by a standard
/// 32-byte one.
fn loraWithStat(a: Allocator) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"rxpk":[{{"time":"2013-03-31T16:21:17.528002Z","tmst":3512348611,
        \\"chan":2,"rfch":0,"freq":866.349812,"stat":1,"modu":"LORA",
        \\"datr":"SF7BW125","codr":"4/6","rssi":-35,"lsnr":5.1,"size":32,
        \\"data":"{s}"}}],
        \\"stat":{{"time":"2014-01-12 08:59:28 GMT","lati":46.24000,"long":3.25230,
        \\"alti":145,"rxnb":2,"rxok":2,"rxfw":2,"ackr":100.0,"dwnb":2,"txnb":2}}}}
    , .{try b64(a, &payload32)});
}

const fsk_rxpk =
    \\{"rxpk":[{"time":"2013-03-31T16:21:17.530974Z","tmms":1048176095000,
    \\"tmst":3512348514,"chan":9,"rfch":1,"freq":869.1,"stat":1,"modu":"FSK",
    \\"datr":50000,"rssi":-75,"size":16,"data":"VEVTVF9QQUNLRVRfMTIzNA==",
    \\"future_field":{"nested":[1,2,3]}}]}
;

const stat_only =
    \\{"stat":{"time":"2014-01-12 08:59:28 GMT","lati":46.24,"long":3.2523,
    \\"alti":145,"rxnb":0,"rxok":0,"rxfw":0,"ackr":0,"dwnb":0,"txnb":0}}
;

fn expectEmpty(p: PushData) !void {
    try testing.expect(p.rxpk.len == 0 and p.stat == null);
}

fn test_item(a: Allocator, stat: i64, datr: []const u8, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"tmst":1,"freq":868,"chan":0,"rfch":0,"stat":{d},"modu":"LORA","datr":"{s}","codr":"4/5","rssi":-120,"lsnr":-7.25,"size":{d},"data":"{s}"}}
    , .{ stat, datr, data.len, try b64(a, data) });
}

test "gwmp json push data" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    var p = try okOf(PushData, try decodePushData(a, try loraWithStat(a)));
    try testing.expectEqual(1, p.rxpk.len);
    const r = p.rxpk[0];
    try testing.expectEqualStrings("2013-03-31T16:21:17.528002Z", r.time.?);
    try testing.expect(r.tmms == null);
    try testing.expectEqual(@as(i64, 3512348611), r.tmst);
    try testing.expect(@abs(r.freq - 866.349812) < 1e-9);
    try testing.expect(r.chan == 2 and r.rfch == 0);
    try testing.expectEqual(CrcStatus.crc_ok, r.stat);
    try testing.expectEqual(@as(i64, -35), r.rssi);
    try testing.expectEqualSlices(u8, &payload32, r.data);
    try testing.expectEqualDeep(RxModulation{ .rx_lora = .{ .data_rate = .{ .spreading_factor = .sf7, .bandwidth = .bw125 }, .coding_rate = .cr4_6, .lsnr = 5.1 } }, r.modulation);
    const s = p.stat.?;
    try testing.expectEqualStrings("2014-01-12 08:59:28 GMT", s.time.?);
    try testing.expect(s.lati.? == 46.24 and s.long.? == 3.2523);
    try testing.expectEqual(@as(?i64, 145), s.alti);
    try testing.expect(s.rxnb.? == 2 and s.rxok.? == 2 and s.rxfw.? == 2 and s.dwnb.? == 2 and s.txnb.? == 2);
    try testing.expectEqual(@as(?f64, 100), s.ackr);

    p = try okOf(PushData, try decodePushData(a, fsk_rxpk));
    try testing.expectEqual(1, p.rxpk.len);
    try testing.expectEqualDeep(RxModulation{ .rx_fsk = .{ .bitrate = 50000 } }, p.rxpk[0].modulation);
    try testing.expectEqual(@as(?i64, 1048176095000), p.rxpk[0].tmms);
    try testing.expectEqualStrings("TEST_PACKET_1234", p.rxpk[0].data);
    try testing.expectEqual(@as(f64, 869.1), p.rxpk[0].freq);
    try testing.expect(p.stat == null);

    p = try okOf(PushData, try decodePushData(a, stat_only));
    try testing.expectEqual(0, p.rxpk.len);
    try testing.expectEqual(@as(?f64, 0), p.stat.?.ackr); // int as float
    try expectEmpty(try okOf(PushData, try decodePushData(a, "{}")));
    try expectEmpty(try okOf(PushData, try decodePushData(a, "{\"rxpk\":[]}")));
    try expectEmpty(try okOf(PushData, try decodePushData(a, "{\"rxpk\":null,\"stat\":null}")));
    const empty_stat = (try okOf(PushData, try decodePushData(a, "{\"stat\":{}}"))).stat.?;
    try testing.expect(empty_stat.time == null and empty_stat.lati == null and empty_stat.txnb == null);

    // Several packets; CRC bad and no CRC; unpadded base64; all SF/BW.
    const multi = try std.fmt.allocPrint(a, "{{\"rxpk\":[{s},{s}]}}", .{ try test_item(a, -1, "SF12BW500", "ab"), try test_item(a, 0, "SF10BW250", "abc") });
    p = try okOf(PushData, try decodePushData(a, multi));
    try testing.expectEqual(2, p.rxpk.len);
    try testing.expectEqual(CrcStatus.crc_bad, p.rxpk[0].stat);
    try testing.expectEqual(CrcStatus.no_crc, p.rxpk[1].stat);
    try testing.expectEqual(@as(f64, 868), p.rxpk[0].freq);
    const m = p.rxpk[0].modulation.rx_lora;
    try testing.expect(m.data_rate.spreading_factor == .sf12 and m.data_rate.bandwidth == .bw500 and m.lsnr == -7.25);
    const unpadded =
        \\{"rxpk":[{"tmst":1,"freq":868.1,"chan":0,"rfch":0,"stat":1,"modu":"LORA","datr":"SF7BW125","codr":"4/5","rssi":-1,"lsnr":1,"size":1,"data":"QQ"}]}
    ;
    try testing.expectEqualStrings("A", (try okOf(PushData, try decodePushData(a, unpadded))).rxpk[0].data);
    const rates = [_]struct { []const u8, SpreadingFactor, Bandwidth }{
        .{ "SF7BW125", .sf7, .bw125 },   .{ "SF8BW250", .sf8, .bw250 },   .{ "SF9BW500", .sf9, .bw500 },
        .{ "SF10BW125", .sf10, .bw125 }, .{ "SF11BW125", .sf11, .bw125 }, .{ "SF12BW125", .sf12, .bw125 },
    };
    for (rates) |e| {
        const dr: LoraDataRate = .{ .spreading_factor = e[1], .bandwidth = e[2] };
        try testing.expectEqual(@as(?LoraDataRate, dr), LoraDataRate.parse(e[0]));
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(e[0], try std.fmt.bufPrint(&buf, "{f}", .{dr}));
    }
    for ([_][]const u8{ "", "SF", "SF6BW125", "SF13BW125", "SF7BW124", "SF7", "BW125", "sf7bw125", "SF7BW125 ", "SF07BW125", "SFBW125", "SF7BW" }) |bad|
        try testing.expect(LoraDataRate.parse(bad) == null);
}

// Error cases. `rx` builds one LoRa rxpk from (key, raw JSON) pairs; a null
// value drops the field.

const base_rx = [_][2][]const u8{
    .{ "tmst", "1" },   .{ "freq", "868.1" },    .{ "chan", "0" },            .{ "rfch", "0" },
    .{ "stat", "1" },   .{ "modu", "\"LORA\"" }, .{ "datr", "\"SF7BW125\"" }, .{ "codr", "\"4/5\"" },
    .{ "rssi", "-40" }, .{ "lsnr", "9.5" },      .{ "size", "3" },            .{ "data", "\"YWJj\"" },
};

fn rx(a: Allocator, overrides: []const Override) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("{\"rxpk\":[{");
    var first = true;
    for (base_rx) |kv| {
        var v: ?[]const u8 = kv[1];
        for (overrides) |o| if (std.mem.eql(u8, o[0], kv[0])) {
            v = o[1];
        };
        if (v) |value| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{s}\":{s}", .{ kv[0], value });
        }
    }
    for (overrides) |o| {
        const in_base = for (base_rx) |kv| {
            if (std.mem.eql(u8, kv[0], o[0])) break true;
        } else false;
        if (!in_base) if (o[1]) |value| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{s}\":{s}", .{ o[0], value });
        };
    }
    try w.writeAll("}]}");
    return out.toOwnedSlice();
}

const Pred = union(enum) {
    missing: []const u8,
    wrong: []const u8,
    invalid: []const u8,
    bad_base64: []const u8,
    invalid_json,
    too_large,
    size_mismatch: struct { field: []const u8, size: i64, decoded: usize },

    fn holds(p: Pred, e: Error) bool {
        return switch (p) {
            .missing => |f| e == .missing_field and std.mem.eql(u8, e.missing_field, f),
            .wrong => |f| e == .wrong_type and std.mem.eql(u8, e.wrong_type.field, f),
            .invalid => |f| e == .invalid_value and std.mem.eql(u8, e.invalid_value.field, f),
            .bad_base64 => |f| e == .bad_base64 and std.mem.eql(u8, e.bad_base64.field, f),
            .invalid_json => e == .invalid_json,
            .too_large => e == .payload_too_large,
            .size_mismatch => |s| e == .size_mismatch and std.mem.eql(u8, e.size_mismatch.field, s.field) and e.size_mismatch.size == s.size and e.size_mismatch.decoded == s.decoded,
        };
    }
};

fn decodeErr(a: Allocator, which: Decoder, input: []const u8) !?Error {
    return switch (which) {
        .push_data => switch (try decodePushData(a, input)) {
            .ok => null,
            .err => |e| e,
        },
        .pull_resp => switch (try decodePullResp(a, input)) {
            .ok => null,
            .err => |e| e,
        },
        .tx_ack => switch (try decodeTxAck(a, input)) {
            .ok => null,
            .err => |e| e,
        },
    };
}

fn expect(a: Allocator, which: Decoder, input: []const u8, pred: Pred) !void {
    const e = try decodeErr(a, which, input) orelse {
        std.debug.print("accepted: {s}\n", .{input});
        return error.TestUnexpectedResult;
    };
    if (!pred.holds(e)) {
        std.debug.print("unexpected error {f} for {s}\n", .{ e, input });
        return error.TestUnexpectedResult;
    }
}

test "gwmp json errors" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    _ = try okOf(PushData, try decodePushData(a, try rx(a, &.{})));
    // Size is checked before parsing.
    const big = try std.mem.concat(a, u8, &.{ "{", &@as([Gwmp.max_json_bytes]u8, @splat(' ')), "}" });
    const e = (try decodeErr(a, .push_data, big)).?;
    try testing.expectEqual(big.len, e.payload_too_large.length);
    try expect(a, .pull_resp, big, .too_large);
    try expect(a, .tx_ack, big, .too_large);
    const at_limit = try std.mem.concat(a, u8, &.{ "{", &@as([Gwmp.max_json_bytes - 2]u8, @splat(' ')), "}" });
    try expectEmpty(try okOf(PushData, try decodePushData(a, at_limit)));
    // Invalid JSON.
    for ([_][]const u8{ "", "{", "{\"rxpk\":[}", "nul", "{} {}", "{\"a\":1,}", "\xff" }) |s| try expect(a, .push_data, s, .invalid_json);
    // Wrong root and container types.
    try expect(a, .push_data, "[]", .{ .wrong = "$" });
    try expect(a, .push_data, "{\"rxpk\":{}}", .{ .wrong = "rxpk" });
    try expect(a, .push_data, "{\"rxpk\":[1]}", .{ .wrong = "rxpk[0]" });
    try expect(a, .push_data, "{\"stat\":[]}", .{ .wrong = "stat" });
    // Missing required fields.
    for ([_][]const u8{ "tmst", "freq", "chan", "rfch", "stat", "modu", "datr", "codr", "rssi", "lsnr", "size", "data" }) |k|
        try expect(a, .push_data, try rx(a, &.{.{ k, null }}), .{ .missing = try std.fmt.allocPrint(a, "rxpk[0].{s}", .{k}) });
    try expect(a, .push_data, try rx(a, &.{.{ "tmst", "null" }}), .{ .missing = "rxpk[0].tmst" });
    // Wrong field types.
    const wrongs = [_][2][]const u8{
        .{ "tmst", "\"1\"" }, .{ "tmst", "1.5" },   .{ "freq", "\"868.1\"" }, .{ "chan", "true" }, .{ "rfch", "[]" },
        .{ "stat", "1.0" },   .{ "modu", "1" },     .{ "datr", "7" },         .{ "codr", "5" },    .{ "rssi", "-40.5" },
        .{ "lsnr", "\"9\"" }, .{ "size", "\"3\"" }, .{ "data", "3" },         .{ "time", "0" },    .{ "tmms", "\"1\"" },
    };
    for (wrongs) |kv| try expect(a, .push_data, try rx(a, &.{.{ kv[0], kv[1] }}), .{ .wrong = try std.fmt.allocPrint(a, "rxpk[0].{s}", .{kv[0]}) });
    const stat_wrongs = [_][2][]const u8{
        .{ "time", "1" },  .{ "lati", "\"46\"" }, .{ "long", "false" }, .{ "alti", "1.5" }, .{ "rxnb", "\"2\"" },
        .{ "rxok", "[]" }, .{ "rxfw", "{}" },     .{ "ackr", "\"1\"" }, .{ "dwnb", "0.5" }, .{ "txnb", "true" },
    };
    for (stat_wrongs) |kv| try expect(a, .push_data, try std.fmt.allocPrint(a, "{{\"stat\":{{\"{s}\":{s}}}}}", .{ kv[0], kv[1] }), .{ .wrong = try std.fmt.allocPrint(a, "stat.{s}", .{kv[0]}) });
    // FSK datr must be a number, not a LoRa string.
    try expect(a, .push_data, try rx(a, &.{.{ "modu", "\"FSK\"" }}), .{ .wrong = "rxpk[0].datr" });
    // Invalid values.
    const invalids = [_][2][]const u8{
        .{ "tmst", "-1" },           .{ "tmst", "4294967296" },  .{ "tmst", "99999999999999999999" }, .{ "chan", "-1" },
        .{ "rfch", "-1" },           .{ "stat", "2" },           .{ "modu", "\"LoRa\"" },             .{ "modu", "\"GFSK\"" },
        .{ "datr", "\"SF6BW125\"" }, .{ "datr", "\"SF7BW62\"" }, .{ "datr", "\"50000\"" },            .{ "codr", "\"4/9\"" },
        .{ "codr", "\"OFF\"" },      .{ "size", "-1" },          .{ "tmms", "-5" },
    };
    for (invalids) |kv| try expect(a, .push_data, try rx(a, &.{.{ kv[0], kv[1] }}), .{ .invalid = try std.fmt.allocPrint(a, "rxpk[0].{s}", .{kv[0]}) });
    try expect(a, .push_data, try rx(a, &.{ .{ "modu", "\"FSK\"" }, .{ "datr", "0" } }), .{ .invalid = "rxpk[0].datr" });
    // tmst at the uint32 bound is fine.
    try testing.expectEqual(@as(i64, 0xFFFF_FFFF), (try okOf(PushData, try decodePushData(a, try rx(a, &.{.{ "tmst", "4294967295" }})))).rxpk[0].tmst);
    // Bad base64.
    for ([_][]const u8{ "!!!!", "YW Jj", "Y", "YWJj=", "-_-_", "QQ=", "=", "QQ===", "Q=Q=", "YWJjZ", "YWJj\\n" }) |d|
        try expect(a, .push_data, try rx(a, &.{ .{ "data", try std.fmt.allocPrint(a, "\"{s}\"", .{d}) }, .{ "size", "0" } }), .{ .bad_base64 = "rxpk[0].data" });
    // size does not match data.
    for ([_]i64{ 0, 2, 4, 255 }) |n|
        try expect(a, .push_data, try rx(a, &.{.{ "size", try std.fmt.allocPrint(a, "{d}", .{n}) }}), .{ .size_mismatch = .{ .field = "rxpk[0].size", .size = n, .decoded = 3 } });
    // The second test_item's error carries its index.
    const one = try rx(a, &.{});
    try expect(a, .push_data, try std.fmt.allocPrint(a, "{{\"rxpk\":[{s},{{}}]}}", .{one[9 .. one.len - 2]}), .{ .missing = "rxpk[1].tmst" });
    // Unknown fields are ignored everywhere.
    _ = try okOf(PushData, try decodePushData(a, try rx(a, &.{ .{ "rssic", "-40" }, .{ "rssis", "-41" }, .{ "foff", "-120" }, .{ "brd", "0" }, .{ "x", "{}" } })));
    try expectEmpty(try okOf(PushData, try decodePushData(a, "{\"rxpk\":[],\"future\":1}")));
    // Errors print.
    for ([_]Error{
        .{ .payload_too_large = .{ .length = 1 } },
        .{ .invalid_json = "x" },
        .{ .wrong_type = .{ .field = "a", .expected = "b" } },
        .{ .missing_field = "a" },
        .{ .invalid_value = .{ .field = "a", .reason = "b" } },
        .{ .bad_base64 = .{ .field = "a", .reason = "b" } },
        .{ .size_mismatch = .{ .field = "a", .size = 1, .decoded = 2 } },
    }) |err| try testing.expect((try std.fmt.allocPrint(a, "{f}", .{err})).len > 0);
}

const test_lora: TxModulation = .{ .tx_lora = .{ .data_rate = .{ .spreading_factor = .sf9, .bandwidth = .bw125 }, .coding_rate = .cr4_5 } };

fn keyCount(body: yojson.Value, key: []const u8) usize {
    var n: usize = 0;
    for (body.assoc) |m| {
        if (std.mem.eql(u8, m.key, key)) n += 1;
    }
    return n;
}

fn rejectsTxpk(a: Allocator, o: TxpkOptions, field: []const u8) !void {
    const e = (try txpk(a, o)).err;
    try testing.expect(e == .invalid_value);
    try testing.expectEqualStrings(field, e.invalid_value.field);
}

test "gwmp json txpk" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    const data = "\x60\x04\x03\x02\x01\x00\x00\x00\x01\x02\x03\x04";
    const cases = [_]TxpkOptions{
        .{ .timing = .immediate, .freq = 869.525, .rfch = 0, .modulation = test_lora, .powe = 27, .ipol = true, .data = data },
        .{ .timing = .{ .tmst = 0xFFFF_FFFF }, .freq = 868.1, .rfch = 1, .modulation = test_lora, .prea = 8, .ncrc = true, .data = data },
        .{ .timing = .{ .tmms = 1_300_000_000_123 }, .freq = 869.0, .rfch = 0, .modulation = .{ .tx_fsk = .{ .bitrate = 50000, .fdev = 25000 } }, .powe = 14, .ipol = false, .prea = 5, .ncrc = false, .data = &@as([max_txpk_data_bytes]u8, @splat(0xAA)) },
        .{ .timing = .{ .tmst = 0 }, .freq = 923.3, .rfch = 0, .modulation = .{ .tx_lora = .{ .data_rate = .{ .spreading_factor = .sf12, .bandwidth = .bw500 }, .coding_rate = .cr4_8 } }, .data = "x" },
    };
    for (cases) |o| {
        const t = try okOf(Txpk, try txpk(a, o));
        const json = try encodePullResp(a, t);
        try testing.expect((try okOf(Txpk, try decodePullResp(a, json))).eql(t));
        try testing.expect(json.len <= Gwmp.max_json_bytes);
        // size is computed and exactly one timing key is written.
        const body = (try yojson.fromString(a, json)).member("txpk").?;
        try testing.expectEqual(@as(i64, @intCast(t.data.len)), body.member("size").?.int);
        try testing.expectEqual(1, keyCount(body, "imme") + keyCount(body, "tmst") + keyCount(body, "tmms"));
        try testing.expectEqual(t.modulation == .tx_fsk, keyCount(body, "fdev") == 1);
        try testing.expectEqual(t.modulation == .tx_lora, keyCount(body, "codr") == 1);
    }
    // A known encoding.
    const known = try okOf(Txpk, try txpk(a, .{ .timing = .immediate, .freq = 869.525, .rfch = 0, .powe = 14, .modulation = test_lora, .data = "ab" }));
    try testing.expectEqualStrings(
        \\{"txpk":{"imme":true,"freq":869.525,"rfch":0,"powe":14,"modu":"LORA","datr":"SF9BW125","codr":"4/5","size":2,"data":"YWI="}}
    , try encodePullResp(a, known));
    // The constructor rejects invalid values.
    try rejectsTxpk(a, .{ .timing = .{ .tmst = -1 }, .freq = 868, .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.tmst");
    try rejectsTxpk(a, .{ .timing = .{ .tmst = 0x1_0000_0000 }, .freq = 868, .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.tmst");
    try rejectsTxpk(a, .{ .timing = .{ .tmms = -1 }, .freq = 868, .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.tmms");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = std.math.nan(f64), .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.freq");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 0, .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.freq");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = std.math.inf(f64), .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.freq");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = -1, .modulation = test_lora, .data = "a" }, "txpk.rfch");
    try rejectsTxpk(a, .{ .prea = 0, .timing = .immediate, .freq = 868, .rfch = 0, .modulation = test_lora, .data = "a" }, "txpk.prea");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = .{ .tx_fsk = .{ .bitrate = 0, .fdev = 1 } }, .data = "a" }, "txpk.datr");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = .{ .tx_fsk = .{ .bitrate = 1, .fdev = 0 } }, .data = "a" }, "txpk.fdev");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = test_lora, .data = "" }, "txpk.size");
    try rejectsTxpk(a, .{ .timing = .immediate, .freq = 868, .rfch = 0, .modulation = test_lora, .data = &@as([256]u8, @splat('a')) }, "txpk.size");
    // Decoder: timing combinations and other errors.
    const body_fmt = "{{\"txpk\":{{{s}\"freq\":868.1,\"rfch\":0,\"modu\":\"LORA\",\"datr\":\"SF7BW125\",\"codr\":\"4/5\",\"size\":1,\"data\":\"QQ==\"}}}}";
    try testing.expectEqualDeep(TxTiming{ .tmst = 5 }, (try okOf(Txpk, try decodePullResp(a, try std.fmt.allocPrint(a, body_fmt, .{"\"imme\":false,\"tmst\":5,"})))).timing);
    _ = try okOf(Txpk, try decodePullResp(a, try std.fmt.allocPrint(a, body_fmt, .{"\"brd\":0,\"ant\":0,\"imme\":true,"})));
    for ([_][]const u8{ "", "\"imme\":false,", "\"imme\":true,\"tmst\":1,", "\"tmst\":1,\"tmms\":2,", "\"imme\":true,\"tmms\":2,", "\"imme\":true,\"tmst\":1,\"tmms\":2," }) |timing|
        try expect(a, .pull_resp, try std.fmt.allocPrint(a, body_fmt, .{timing}), .{ .invalid = "txpk" });
    try expect(a, .pull_resp, try std.fmt.allocPrint(a, body_fmt, .{"\"imme\":1,"}), .{ .wrong = "txpk.imme" });
    try expect(a, .pull_resp, "{}", .{ .missing = "txpk" });
    try expect(a, .pull_resp, "{\"txpk\":[]}", .{ .wrong = "txpk" });
    const se = (try decodeErr(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","codr":"4/5","size":2,"data":"QQ=="}}
    )).?;
    try testing.expectEqualStrings("txpk.size", se.size_mismatch.field);
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","codr":"4/5","data":"QQ=="}}
    , .{ .missing = "txpk.size" });
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"FSK","datr":50000,"size":1,"data":"QQ=="}}
    , .{ .missing = "txpk.fdev" });
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","size":1,"data":"QQ=="}}
    , .{ .missing = "txpk.codr" });
    try expect(a, .pull_resp,
        \\{"txpk":{"imme":true,"freq":868.1,"rfch":0,"modu":"LORA","datr":"SF7BW125","codr":"4/5","size":1,"data":"Q!=="}}
    , .{ .bad_base64 = "txpk.data" });
}

test "gwmp json tx ack" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    const values = [_]struct { []const u8, TxAck }{
        .{ "NONE", .no_error },                     .{ "TOO_LATE", .too_late },                 .{ "TOO_EARLY", .too_early },
        .{ "COLLISION_PACKET", .collision_packet }, .{ "COLLISION_BEACON", .collision_beacon }, .{ "TX_FREQ", .tx_freq },
        .{ "TX_POWER", .tx_power },                 .{ "GPS_UNLOCKED", .gps_unlocked },         .{ "SOMETHING_NEW", .{ .other = "SOMETHING_NEW" } },
    };
    for (values) |v| {
        const json = try std.fmt.allocPrint(a, "{{\"txpk_ack\":{{\"error\":\"{s}\"}}}}", .{v[0]});
        try testing.expect((try okOf(TxAck, try decodeTxAck(a, json))).eql(v[1]));
        try testing.expectEqualStrings(v[0], v[1].toString());
        try testing.expect(TxAck.ofString(v[0]).eql(v[1]));
    }
    try testing.expect((try okOf(TxAck, try decodeTxAck(a, ""))) == .no_error);
    try testing.expect((try okOf(TxAck, try decodeTxAck(a, "{\"txpk_ack\":{}}"))) == .no_error);
    try testing.expect((try okOf(TxAck, try decodeTxAck(a, "{\"txpk_ack\":{\"warn\":\"TX_POWER\",\"value\":20}}"))) == .no_error);
    try expect(a, .tx_ack, "{}", .{ .missing = "txpk_ack" });
    try expect(a, .tx_ack, "{\"txpk_ack\":\"NONE\"}", .{ .wrong = "txpk_ack" });
    try expect(a, .tx_ack, "{\"txpk_ack\":{\"error\":1}}", .{ .wrong = "txpk_ack.error" });
    try expect(a, .tx_ack, " ", .invalid_json);
}

/// Decoding must return (ok or a typed error), never fail otherwise; the
/// testing allocator catches leaks and the arena is reset per input.
fn neverRaises(s: []const u8) !void {
    var arena = Arena.init();
    defer arena.deinit();
    _ = try decodePushData(arena.a(), s);
    _ = try decodePullResp(arena.a(), s);
    _ = try decodeTxAck(arena.a(), s);
}

test "gwmp json robustness" {
    var arena = Arena.init();
    defer arena.deinit();
    const a = arena.a();
    const t = try okOf(Txpk, try txpk(a, .{ .timing = .{ .tmst = 7 }, .freq = 868.1, .rfch = 0, .modulation = test_lora, .data = "abc" }));
    const samples = [_][]const u8{ try loraWithStat(a), fsk_rxpk, stat_only, try rx(a, &.{}), try encodePullResp(a, t), "{\"txpk_ack\":{\"error\":\"TOO_LATE\"}}" };
    for (samples) |s| for (0..s.len + 1) |n| try neverRaises(s[0..n]);
    var prng: std.Random.DefaultPrng = .init(0x6a50_2026);
    const r = prng.random();
    const alphabet = "{}[]\":,0123456789.-+eEtruefalsnl rxpkdatsizeQ=/\\";
    var buf: [64]u8 = undefined;
    for (0..20_000) |_| {
        const n = r.uintLessThan(usize, 64);
        for (buf[0..n]) |*c| c.* = if (r.boolean()) r.int(u8) else alphabet[r.uintLessThan(usize, alphabet.len)];
        try neverRaises(buf[0..n]);
    }
    // Byte flips in valid samples.
    for (samples) |s| {
        const b = try a.dupe(u8, s);
        for (0..2_000) |_| {
            @memcpy(b, s);
            for (0..1 + r.uintLessThan(usize, 3)) |_| b[r.uintLessThan(usize, b.len)] = r.int(u8);
            try neverRaises(b);
        }
    }
    // Deep nesting stays within the size bound and does not fail.
    const depth = Gwmp.max_json_bytes / 2 - 1;
    try neverRaises(&(@as([depth]u8, @splat('[')) ++ @as([depth]u8, @splat(']'))));
    try neverRaises(&@as([Gwmp.max_json_bytes]u8, @splat('[')));
}

// PORT STATUS
// source: test/lorawan/gwmp_json_test.ml
// status: complete
// divergences: random corpora use `std.Random.DefaultPrng` (seed
//   0x6a502026) instead of OCaml's `Random.State.make [|0x6a50; 2026|]`;
//   "never raises" means every decoder returns ok or a typed error with no
//   leak.
