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
const Result = @import("../../result.zig").Result;
const yojson = @import("../../compat/yojson.zig");
const ocaml_fmt = @import("../../compat/ocaml_fmt.zig");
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

    fn invalid(d: *D, f: Field, comptime fmt: []const u8, args: anytype) Fail {
        return d.fail(.{ .invalid_value = .{ .field = try d.path(f), .reason = try std.fmt.allocPrint(d.arena, fmt, args) } });
    }

    /// `Printf "%S"` of `s`, for reasons.
    fn quoted(d: *D, s: []const u8) Allocator.Error![]const u8 {
        var out: Writer.Allocating = .init(d.arena);
        ocaml_fmt.writeEscapedString(&out.writer, s) catch return error.OutOfMemory;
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
