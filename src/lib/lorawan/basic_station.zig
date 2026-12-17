//! Pure JSON codec for Semtech LoRa Basics Station LNS protocol 2. See
//! https://doc.sm.tc/station/tcproto.html. On the wire, `FOpts`,
//! `FRMPayload` and `pdu` are hexadecimal.
//!
//! Decoders take an arena: decoded strings and byte payloads live there.
//! Encoders write the same bytes as `Yojson.Safe.to_string ~std:true`.
//!
//! Port of lib/basic_station/basic_station.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Result = @import("../result.zig").Result;
const yojson = @import("../compat/yojson.zig");
const Phy = @import("codec.zig").PhyPayload;
const Json = yojson.Value;

pub const Limits = struct { max_bytes: usize, max_depth: usize };

/// 16 KiB and 16 nested objects/arrays, counting the root. Decoders apply
/// any stricter caller limits before parsing.
pub const default_limits: Limits = .{ .max_bytes = 16_384, .max_depth = 16 };

/// Field names and reasons are static text; `unknown_msgtype` borrows the
/// decode arena.
pub const DecodeError = union(enum) {
    too_large: struct { length: usize, max: usize },
    too_deep: struct { max: usize },
    invalid_json,
    missing_field: []const u8,
    wrong_type: struct { field: []const u8, expected: []const u8 },
    invalid_value: struct { field: []const u8, reason: []const u8 },
    bad_hex: []const u8,
    unknown_msgtype: []const u8,
    invalid_phy_payload: Phy.Error,
};

pub const Version = struct {
    station: []const u8,
    firmware: []const u8,
    package: []const u8,
    model: []const u8,
    protocol: i64,
    features: []const u8,
};

pub const Upinfo = struct { rctx: i64, xtime: i64, gpstime: i64, rssi: f64, snr: f64 };

/// Frequency in Hz, GPS time in microseconds (zero means unavailable).
/// `RefTime` is optional round-trip monitoring metadata.
pub const Radio = struct { ref_time: ?f64, dr: u8, freq: u32, upinfo: Upinfo };

/// `fcnt` holds the unsigned 16-bit wire counter. `dev_addr` and `mic`
/// retain the exact bit patterns of the signed wire JSON integers. Only
/// `decodeGatewayMessage` builds values that satisfy `updfToPhyPayload`.
pub const Updf = struct {
    mhdr: u8,
    dev_addr: i32,
    fctrl: u8,
    fcnt: u16,
    fopts: []const u8,
    fport: ?u8,
    frm_payload: []const u8,
    mic: i32,
    radio: Radio,
};

pub const Jreq = struct {
    mhdr: u8,
    join_eui: u64,
    dev_eui: u64,
    dev_nonce: u16,
    mic: i32,
    radio: Radio,
};

pub const Propdf = struct { phy_payload: []const u8, radio: Radio };

pub const Dntxed = struct {
    diid: i64,
    dev_eui: u64,
    rctx: i64,
    xtime: i64,
    txtime: f64,
    gpstime: i64,
};

pub const Incoming = union(enum) {
    version: Version,
    updf: Updf,
    jreq: Jreq,
    propdf: Propdf,
    dntxed: Dntxed,
    timesync_request: struct { txtime: i64 },
};

/// EUI bit pattern, accepting ID6, EUI strings and numeric identities.
pub const RouterInfoRequest = struct { router: u64 };

fn invalid(comptime T: type, field: []const u8, reason: []const u8) Result(T, DecodeError) {
    return .{ .err = .{ .invalid_value = .{ .field = field, .reason = reason } } };
}

fn wrong(comptime T: type, field: []const u8, expected: []const u8) Result(T, DecodeError) {
    return .{ .err = .{ .wrong_type = .{ .field = field, .expected = expected } } };
}

fn check(field: []const u8, reason: []const u8, condition: bool) ?DecodeError {
    return if (condition) null else .{ .invalid_value = .{ .field = field, .reason = reason } };
}

/// Rejects comments, NaN and Infinity (which Yojson accepts) so brackets in
/// comments can never hide depth changes; escapes only matter in strings.
fn checkDepth(max: usize, raw: []const u8) ?DecodeError {
    var depth: usize = 0;
    var i: usize = 0;
    var in_string = false;
    while (i < raw.len) {
        const ch = raw[i];
        if (in_string) {
            switch (ch) {
                '\\' => i += 2,
                '"' => {
                    in_string = false;
                    i += 1;
                },
                else => {
                    if (ch < ' ') return .invalid_json;
                    i += 1;
                },
            }
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '{', '[' => {
                if (depth >= max) return .{ .too_deep = .{ .max = max } };
                depth += 1;
            },
            '}', ']' => {
                if (depth == 0) return .invalid_json;
                depth -= 1;
            },
            '/', 'N', 'I' => return .invalid_json,
            else => {},
        }
        i += 1;
    }
    if (in_string) return .invalid_json;
    return null;
}

const Fields = []const Json.Member;

fn objectOf(field: []const u8, value: Json) Result(Fields, DecodeError) {
    return switch (value) {
        .assoc => |fields| .{ .ok = fields },
        else => wrong(Fields, field, "object"),
    };
}

fn decodeObject(arena: Allocator, limits: Limits, raw: []const u8) Allocator.Error!Result(Fields, DecodeError) {
    const max = @min(limits.max_bytes, default_limits.max_bytes);
    if (raw.len > max) return .{ .err = .{ .too_large = .{ .length = raw.len, .max = max } } };
    if (checkDepth(@min(limits.max_depth, default_limits.max_depth), raw)) |e| return .{ .err = e };
    const json = yojson.fromString(arena, raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return .{ .err = .invalid_json },
    };
    return objectOf("$", json);
}

fn lookup(fields: Fields, name: []const u8) ?Json {
    for (fields) |m| if (std.mem.eql(u8, m.key, name)) return m.value;
    return null;
}

/// `field ?prefix fields name decode`: `decode` is `fn (path, value)`.
fn get(comptime T: type, fields: Fields, comptime path: []const u8, comptime name: []const u8, decode: anytype) Result(T, DecodeError) {
    const value = lookup(fields, name) orelse return .{ .err = .{ .missing_field = path ++ name } };
    return decode.f(path ++ name, value);
}

fn stringOf(field: []const u8, value: Json) Result([]const u8, DecodeError) {
    return switch (value) {
        .string => |s| .{ .ok = s },
        else => wrong([]const u8, field, "string"),
    };
}

fn int64Of(field: []const u8, value: Json) Result(i64, DecodeError) {
    return switch (value) {
        .int => |n| .{ .ok = n },
        .intlit => |text| if (std.fmt.parseInt(i64, text, 10)) |n| .{ .ok = n } else |_| invalid(i64, field, "outside signed 64-bit range"),
        else => wrong(i64, field, "integer"),
    };
}

fn ranged(field: []const u8, low: i64, high: i64, value: Json) Result(i64, DecodeError) {
    return switch (int64Of(field, value)) {
        .ok => |n| if (n >= low and n <= high) .{ .ok = n } else invalid(i64, field, "integer out of range"),
        .err => |e| .{ .err = e },
    };
}

fn Ranged(comptime T: type, comptime low: i64, comptime high: i64) type {
    return struct {
        fn f(field: []const u8, value: Json) Result(T, DecodeError) {
            return switch (ranged(field, low, high, value)) {
                .ok => |n| .{ .ok = @intCast(n) },
                .err => |e| .{ .err = e },
            };
        }
    };
}

const Int32 = struct {
    fn f(field: []const u8, value: Json) Result(i32, DecodeError) {
        return Ranged(i32, -0x80000000, 0x7fffffff).f(field, value);
    }
};
const Gps = Ranged(i64, 0, std.math.maxInt(i64));
const Frequency = Ranged(u32, 1, 0xffffffff);
const DataRateIndex = Ranged(u8, 0, 15);
const Octet = Ranged(u8, 0, 255);
const Int64 = struct {
    fn f(field: []const u8, value: Json) Result(i64, DecodeError) {
        return int64Of(field, value);
    }
};
const String = struct {
    fn f(field: []const u8, value: Json) Result([]const u8, DecodeError) {
        return stringOf(field, value);
    }
};
const Object = struct {
    fn f(field: []const u8, value: Json) Result(Fields, DecodeError) {
        return objectOf(field, value);
    }
};

fn numberOf(field: []const u8, value: Json) Result(f64, DecodeError) {
    const parsed: ?f64 = switch (value) {
        .float => |n| n,
        .int => |n| @floatFromInt(n),
        .intlit => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
    const n = parsed orelse return wrong(f64, field, "number");
    if (!std.math.isFinite(n)) return invalid(f64, field, "expected finite number");
    return .{ .ok = n };
}

const Number = struct {
    fn f(field: []const u8, value: Json) Result(f64, DecodeError) {
        return numberOf(field, value);
    }
};

fn hexDigit(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => 10 + ch - 'a',
        'A'...'F' => 10 + ch - 'A',
        else => null,
    };
}

/// Hex text of at most `max` bytes, decoded into `out`.
fn hexInto(max: usize, field: []const u8, text: []const u8, out: []u8) Result([]u8, DecodeError) {
    if (text.len > 2 * max) return invalid([]u8, field, "hex payload too long");
    if (text.len % 2 != 0) return .{ .err = .{ .bad_hex = field } };
    const bytes = out[0 .. text.len / 2];
    for (bytes, 0..) |*b, i| {
        const high = hexDigit(text[2 * i]) orelse return .{ .err = .{ .bad_hex = field } };
        const low = hexDigit(text[2 * i + 1]) orelse return .{ .err = .{ .bad_hex = field } };
        b.* = high << 4 | low;
    }
    return .{ .ok = bytes };
}

fn Hex(comptime max: usize) type {
    return struct {
        threadlocal var scratch: [max]u8 = undefined;
        fn f(field: []const u8, value: Json) Result([]const u8, DecodeError) {
            const text = switch (stringOf(field, value)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            return switch (hexInto(max, field, text, &scratch)) {
                .ok => |b| .{ .ok = b },
                .err => |e| .{ .err = e },
            };
        }
    };
}

fn euiOf(field: []const u8, value: Json) Result(u64, DecodeError) {
    const text = switch (stringOf(field, value)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    var digits: [16]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '-');
    var n: usize = 0;
    var ok = true;
    while (parts.next()) |part| : (n += 1) {
        if (n >= 8 or part.len != 2) {
            ok = false;
            break;
        }
        digits[2 * n] = part[0];
        digits[2 * n + 1] = part[1];
    }
    if (!ok or n != 8) return invalid(u64, field, "expected EUI as eight hyphen-separated octets");
    var bytes: [8]u8 = undefined;
    return switch (hexInto(8, field, &digits, &bytes)) {
        .ok => .{ .ok = std.mem.readInt(u64, &bytes, .big) },
        .err => |e| .{ .err = e },
    };
}

const Eui = struct {
    fn f(field: []const u8, value: Json) Result(u64, DecodeError) {
        return euiOf(field, value);
    }
};

/// ID6: four colon-separated groups of 1–4 hex digits, with at most one
/// `::` standing for one or more zero groups.
pub fn parseId6(value: []const u8) ?u64 {
    var parts: [4][]const u8 = undefined;
    var n: usize = 0;
    const Groups = struct {
        /// `groups text`: [] for "", else the ':'-separated parts.
        fn add(text: []const u8, out: *[4][]const u8, count: *usize, overflow: *bool) void {
            if (text.len == 0) return;
            var it = std.mem.splitScalar(u8, text, ':');
            while (it.next()) |g| {
                if (count.* == 4) {
                    overflow.* = true;
                    return;
                }
                out[count.*] = g;
                count.* += 1;
            }
        }
    };
    var overflow = false;
    if (std.mem.indexOf(u8, value, "::")) |index| {
        var left: [4][]const u8 = undefined;
        var right: [4][]const u8 = undefined;
        var nl: usize = 0;
        var nr: usize = 0;
        Groups.add(value[0..index], &left, &nl, &overflow);
        Groups.add(value[index + 2 ..], &right, &nr, &overflow);
        if (overflow or nl + nr >= 4) return null; // missing <= 0
        for (left[0..nl]) |g| {
            parts[n] = g;
            n += 1;
        }
        for (0..4 - nl - nr) |_| {
            parts[n] = "0";
            n += 1;
        }
        for (right[0..nr]) |g| {
            parts[n] = g;
            n += 1;
        }
    } else {
        Groups.add(value, &parts, &n, &overflow);
        if (overflow) return null;
    }
    if (n != 4 or std.mem.indexOfScalar(u8, value, ':') == null) return null;
    var result: u64 = 0;
    for (parts) |part| {
        if (part.len < 1 or part.len > 4) return null;
        var group: u64 = 0;
        for (part) |ch| group = group * 16 + (hexDigit(ch) orelse return null);
        result = result << 16 | group;
    }
    return result;
}

fn routerId(field: []const u8, value: Json) Result(u64, DecodeError) {
    switch (value) {
        .string => |s| {
            if (std.mem.indexOfScalar(u8, s, ':') != null) {
                return if (parseId6(s)) |n| .{ .ok = n } else invalid(u64, field, "invalid ID6");
            }
            return euiOf(field, value);
        },
        .intlit => |digits| if (!std.mem.startsWith(u8, digits, "-")) {
            return if (std.fmt.parseInt(u64, digits, 10)) |n| .{ .ok = n } else |_| invalid(u64, field, "outside 64-bit EUI range");
        } else return switch (int64Of(field, value)) {
            .ok => |n| .{ .ok = @bitCast(n) },
            .err => |e| .{ .err = e },
        },
        .int => |n| return .{ .ok = @bitCast(n) },
        else => return wrong(u64, field, "ID6 string, EUI string or integer"),
    }
}

const RouterId = struct {
    fn f(field: []const u8, value: Json) Result(u64, DecodeError) {
        return routerId(field, value);
    }
};

fn unwrap(comptime T: type, r: Result(T, DecodeError), err: *DecodeError) ?T {
    return switch (r) {
        .ok => |v| v,
        .err => |e| {
            err.* = e;
            return null;
        },
    };
}

pub fn decodeRouterInfoRequest(arena: Allocator, limits: Limits, raw: []const u8) Allocator.Error!Result(RouterInfoRequest, DecodeError) {
    const fields = switch (try decodeObject(arena, limits, raw)) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    return switch (get(u64, fields, "", "router", RouterId)) {
        .ok => |router| .{ .ok = .{ .router = router } },
        .err => |e| .{ .err = e },
    };
}

fn decodeRadio(fields: Fields, err: *DecodeError) ?Radio {
    const ref_time: ?f64 = if (lookup(fields, "RefTime")) |v| (unwrap(f64, numberOf("RefTime", v), err) orelse return null) else null;
    const dr = unwrap(u8, get(u8, fields, "", "DR", DataRateIndex), err) orelse return null;
    const freq = unwrap(u32, get(u32, fields, "", "Freq", Frequency), err) orelse return null;
    const upinfo = unwrap(Fields, get(Fields, fields, "", "upinfo", Object), err) orelse return null;
    const rctx = unwrap(i64, get(i64, upinfo, "upinfo.", "rctx", Int64), err) orelse return null;
    const xtime = unwrap(i64, get(i64, upinfo, "upinfo.", "xtime", Int64), err) orelse return null;
    const gpstime = unwrap(i64, get(i64, upinfo, "upinfo.", "gpstime", Gps), err) orelse return null;
    const rssi = unwrap(f64, get(f64, upinfo, "upinfo.", "rssi", Number), err) orelse return null;
    const snr = unwrap(f64, get(f64, upinfo, "upinfo.", "snr", Number), err) orelse return null;
    return .{ .ref_time = ref_time, .dr = dr, .freq = freq, .upinfo = .{ .rctx = rctx, .xtime = xtime, .gpstime = gpstime, .rssi = rssi, .snr = snr } };
}

/// Reassembles the original radio bytes into `out`, including reserved MHDR
/// bits, and validates the frame through the PHYPayload codec.
pub fn updfToPhyPayload(updf: Updf, out: *[Phy.max_phy_payload_bytes]u8) Result([]const u8, DecodeError) {
    const R = Result([]const u8, DecodeError);
    if (check("FCtrl", "FOptsLen does not match FOpts", updf.fctrl & 15 == updf.fopts.len)) |e| return .{ .err = e };
    if (check("FRMPayload", "payload requires a port", updf.fport != null or updf.frm_payload.len == 0)) |e| return .{ .err = e };
    const length = 12 + updf.fopts.len + updf.frm_payload.len + @intFromBool(updf.fport != null);
    if (check("FRMPayload", "PHYPayload exceeds 255 bytes", length <= Phy.max_phy_payload_bytes)) |e| return .{ .err = e };
    var w: Writer = .fixed(out);
    w.writeByte(updf.mhdr) catch unreachable;
    w.writeInt(i32, updf.dev_addr, .little) catch unreachable;
    w.writeByte(updf.fctrl) catch unreachable;
    w.writeInt(u16, updf.fcnt, .little) catch unreachable;
    w.writeAll(updf.fopts) catch unreachable;
    if (updf.fport) |p| w.writeByte(p) catch unreachable;
    w.writeAll(updf.frm_payload) catch unreachable;
    w.writeInt(i32, updf.mic, .little) catch unreachable;
    const raw = w.buffered();
    return switch (Phy.decode(null, raw)) {
        .ok => |packet| switch (packet.payload) {
            .unconfirmed_data_up, .confirmed_data_up => R{ .ok = raw },
            else => invalid([]const u8, "MHdr", "expected data uplink MType"),
        },
        .err => |e| .{ .err = .{ .invalid_phy_payload = e } },
    };
}

fn versionLabel(field: []const u8, value: Json) Result([]const u8, DecodeError) {
    return switch (value) {
        .null => .{ .ok = "" },
        else => stringOf(field, value),
    };
}

const VersionLabel = struct {
    fn f(field: []const u8, value: Json) Result([]const u8, DecodeError) {
        return versionLabel(field, value);
    }
};

/// Copies a scratch hex decode into the arena.
fn own(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    return arena.dupe(u8, bytes);
}

pub fn decodeGatewayMessage(arena: Allocator, limits: Limits, raw: []const u8) Allocator.Error!Result(Incoming, DecodeError) {
    const fields = switch (try decodeObject(arena, limits, raw)) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    var err: DecodeError = undefined;
    const msgtype = unwrap([]const u8, get([]const u8, fields, "", "msgtype", String), &err) orelse return .{ .err = err };
    if (std.mem.eql(u8, msgtype, "version")) {
        const station = unwrap([]const u8, get([]const u8, fields, "", "station", String), &err) orelse return .{ .err = err };
        const firmware = unwrap([]const u8, get([]const u8, fields, "", "firmware", VersionLabel), &err) orelse return .{ .err = err };
        const package = unwrap([]const u8, get([]const u8, fields, "", "package", VersionLabel), &err) orelse return .{ .err = err };
        const model = unwrap([]const u8, get([]const u8, fields, "", "model", String), &err) orelse return .{ .err = err };
        const features = unwrap([]const u8, get([]const u8, fields, "", "features", String), &err) orelse return .{ .err = err };
        const protocol = unwrap(i64, get(i64, fields, "", "protocol", Ranged(i64, 2, 2)), &err) orelse return .{ .err = err };
        return .{ .ok = .{ .version = .{ .station = station, .firmware = firmware, .package = package, .model = model, .protocol = protocol, .features = features } } };
    }
    if (std.mem.eql(u8, msgtype, "updf")) {
        const mhdr = unwrap(u8, get(u8, fields, "", "MHdr", Octet), &err) orelse return .{ .err = err };
        if (check("MHdr", "expected data uplink MType", mhdr >> 5 == 2 or mhdr >> 5 == 4)) |e| return .{ .err = e };
        const dev_addr = unwrap(i32, get(i32, fields, "", "DevAddr", Int32), &err) orelse return .{ .err = err };
        const fctrl = unwrap(u8, get(u8, fields, "", "FCtrl", Octet), &err) orelse return .{ .err = err };
        const fcnt = unwrap(u16, get(u16, fields, "", "FCnt", Ranged(u16, 0, 0xffff)), &err) orelse return .{ .err = err };
        const fopts = try own(arena, unwrap([]const u8, get([]const u8, fields, "", "FOpts", Hex(15)), &err) orelse return .{ .err = err });
        const port = unwrap(i16, get(i16, fields, "", "FPort", Ranged(i16, -1, 255)), &err) orelse return .{ .err = err };
        const fport: ?u8 = if (port == -1) null else @intCast(port);
        const frm_payload = try own(arena, unwrap([]const u8, get([]const u8, fields, "", "FRMPayload", Hex(Phy.max_phy_payload_bytes)), &err) orelse return .{ .err = err });
        const mic = unwrap(i32, get(i32, fields, "", "MIC", Int32), &err) orelse return .{ .err = err };
        const radio = decodeRadio(fields, &err) orelse return .{ .err = err };
        const updf: Updf = .{ .mhdr = mhdr, .dev_addr = dev_addr, .fctrl = fctrl, .fcnt = fcnt, .fopts = fopts, .fport = fport, .frm_payload = frm_payload, .mic = mic, .radio = radio };
        var buf: [Phy.max_phy_payload_bytes]u8 = undefined;
        return switch (updfToPhyPayload(updf, &buf)) {
            .ok => .{ .ok = .{ .updf = updf } },
            .err => |e| .{ .err = e },
        };
    }
    if (std.mem.eql(u8, msgtype, "jreq")) {
        const mhdr = unwrap(u8, get(u8, fields, "", "MHdr", Octet), &err) orelse return .{ .err = err };
        if (check("MHdr", "expected R1 join request", mhdr & 0xe3 == 0)) |e| return .{ .err = e };
        const join_eui = unwrap(u64, get(u64, fields, "", "JoinEui", Eui), &err) orelse return .{ .err = err };
        const dev_eui = unwrap(u64, get(u64, fields, "", "DevEui", Eui), &err) orelse return .{ .err = err };
        const dev_nonce = unwrap(u16, get(u16, fields, "", "DevNonce", Ranged(u16, 0, 0xffff)), &err) orelse return .{ .err = err };
        const mic = unwrap(i32, get(i32, fields, "", "MIC", Int32), &err) orelse return .{ .err = err };
        const radio = decodeRadio(fields, &err) orelse return .{ .err = err };
        return .{ .ok = .{ .jreq = .{ .mhdr = mhdr, .join_eui = join_eui, .dev_eui = dev_eui, .dev_nonce = dev_nonce, .mic = mic, .radio = radio } } };
    }
    if (std.mem.eql(u8, msgtype, "propdf")) {
        const phy_payload = try own(arena, unwrap([]const u8, get([]const u8, fields, "", "FRMPayload", Hex(Phy.max_phy_payload_bytes)), &err) orelse return .{ .err = err });
        if (check("FRMPayload", "expected proprietary MType", phy_payload.len != 0 and phy_payload[0] >> 5 == 7)) |e| return .{ .err = e };
        const radio = decodeRadio(fields, &err) orelse return .{ .err = err };
        return .{ .ok = .{ .propdf = .{ .phy_payload = phy_payload, .radio = radio } } };
    }
    if (std.mem.eql(u8, msgtype, "dntxed")) {
        const diid = unwrap(i64, get(i64, fields, "", "diid", Int64), &err) orelse return .{ .err = err };
        const dev_eui = unwrap(u64, get(u64, fields, "", "DevEui", Eui), &err) orelse return .{ .err = err };
        const rctx = unwrap(i64, get(i64, fields, "", "rctx", Int64), &err) orelse return .{ .err = err };
        const xtime = unwrap(i64, get(i64, fields, "", "xtime", Int64), &err) orelse return .{ .err = err };
        const txtime = unwrap(f64, get(f64, fields, "", "txtime", Number), &err) orelse return .{ .err = err };
        const gpstime = unwrap(i64, get(i64, fields, "", "gpstime", Gps), &err) orelse return .{ .err = err };
        return .{ .ok = .{ .dntxed = .{ .diid = diid, .dev_eui = dev_eui, .rctx = rctx, .xtime = xtime, .txtime = txtime, .gpstime = gpstime } } };
    }
    if (std.mem.eql(u8, msgtype, "timesync")) {
        const txtime = unwrap(i64, get(i64, fields, "", "txtime", Int64), &err) orelse return .{ .err = err };
        return .{ .ok = .{ .timesync_request = .{ .txtime = txtime } } };
    }
    return .{ .err = .{ .unknown_msgtype = msgtype } };
}

// ------------------------------------------------------------- encoding

pub const DataRate = union(enum) {
    unavailable,
    fsk: struct { downlink_only: bool },
    lora: struct { spreading_factor: i64, bandwidth_khz: i64, downlink_only: bool },
};

pub const Channel = struct { radio_index: i64, if_hz: i64 };

pub const LoraChannel = struct { channel: Channel, bandwidth_hz: i64, spreading_factor: i64 };

/// Null disables a radio/channel. Radio frequencies are in Hz and
/// `chan_multi_sf` has eight entries, in channel-index order.
pub const Sx1301Conf = struct {
    radio_0: ?i64,
    radio_1: ?i64,
    chan_fsk: ?Channel,
    chan_lora_std: ?LoraChannel,
    chan_multi_sf: []const ?Channel,
};

pub const Beacon = struct { dr: i64, layout: [3]i64, freqs: []const i64 };

/// An encoded `router_config` message (owned JSON bytes).
pub const RouterConfig = struct {
    json: []const u8,

    pub fn deinit(self: RouterConfig, gpa: Allocator) void {
        gpa.free(self.json);
    }
};

pub const RouterConfigOptions = struct {
    net_ids: ?[]const i64 = null,
    /// Unsigned EUI bounds.
    join_eui_ranges: ?[]const [2]u64 = null,
    region: ?[]const u8 = null,
    max_eirp: ?f64 = null,
    beacon: ?Beacon = null,
    nocca: ?bool = null,
    nodc: ?bool = null,
    nodwell: ?bool = null,
    freq_range: [2]i64,
    data_rates: []const DataRate,
    concentrators: []const Sx1301Conf,
};

/// Writes JSON while validating; a validation failure abandons the output.
const Enc = struct {
    w: *Writer,
    first: bool = true,
    failure: ?DecodeError = null,

    const Fail = error{ Invalid, WriteFailed };

    fn fail(self: *Enc, e: DecodeError) Fail {
        self.failure = e;
        return error.Invalid;
    }

    fn need(self: *Enc, field: []const u8, reason: []const u8, condition: bool) Fail!void {
        if (!condition) return self.fail(.{ .invalid_value = .{ .field = field, .reason = reason } });
    }

    fn validInt(self: *Enc, field: []const u8, low: i64, high: i64, n: i64) Fail!void {
        try self.need(field, "integer out of range", low <= n and n <= high);
    }

    fn validFreq(self: *Enc, field: []const u8, n: i64) Fail!void {
        try self.validInt(field, 1, 0xffffffff, n);
    }

    fn key(self: *Enc, name: []const u8) Fail!void {
        if (!self.first) try self.w.writeByte(',');
        self.first = false;
        try yojson.writeString(self.w, name);
        try self.w.writeByte(':');
    }

    fn int(self: *Enc, name: []const u8, n: i64) Fail!void {
        try self.key(name);
        try self.w.print("{d}", .{n});
    }

    fn boolean(self: *Enc, name: []const u8, b: bool) Fail!void {
        try self.key(name);
        try self.w.writeAll(if (b) "true" else "false");
    }

    fn string(self: *Enc, name: []const u8, s: []const u8) Fail!void {
        try self.key(name);
        try yojson.writeString(self.w, s);
    }

    fn ints(self: *Enc, values: []const i64) Fail!void {
        try self.w.writeByte('[');
        for (values, 0..) |n, i| {
            if (i != 0) try self.w.writeByte(',');
            try self.w.print("{d}", .{n});
        }
        try self.w.writeByte(']');
    }

    fn open(self: *Enc) Fail!void {
        try self.w.writeByte('{');
        self.first = true;
    }

    fn close(self: *Enc) Fail!void {
        try self.w.writeByte('}');
        self.first = false;
    }
};

fn encodeRate(e: *Enc, rate: DataRate) Enc.Fail!void {
    switch (rate) {
        // Semtech's s2e.c interprets a negative SF as an unavailable data rate.
        .unavailable => try e.ints(&.{ -1, 0, 0 }),
        .fsk => |f| try e.ints(&.{ 0, 0, @intFromBool(f.downlink_only) }),
        .lora => |l| {
            try e.validInt("DRs", 7, 12, l.spreading_factor);
            try e.need("DRs", "expected LoRa bandwidth 125, 250 or 500 kHz", l.bandwidth_khz == 125 or l.bandwidth_khz == 250 or l.bandwidth_khz == 500);
            try e.ints(&.{ l.spreading_factor, l.bandwidth_khz, @intFromBool(l.downlink_only) });
        },
    }
}

fn encodeRadio(e: *Enc, comptime field: []const u8, radio: ?i64) Enc.Fail!void {
    try e.key(field);
    try e.open();
    if (radio) |freq| {
        try e.validFreq(field ++ ".freq", freq);
        try e.boolean("enable", true);
        try e.int("freq", freq);
    } else try e.boolean("enable", false);
    try e.close();
}

fn channelFields(e: *Enc, field: []const u8, channel: Channel) Enc.Fail!void {
    try e.validInt(radioField(field), 0, 1, channel.radio_index);
    try e.validInt(ifField(field), -0x80000000, 0x7fffffff, channel.if_hz);
    try e.boolean("enable", true);
    try e.int("radio", channel.radio_index);
    try e.int("if", channel.if_hz);
}

const channel_names = [_][]const u8{ "chan_FSK", "chan_Lora_std", "chan_multiSF_0", "chan_multiSF_1", "chan_multiSF_2", "chan_multiSF_3", "chan_multiSF_4", "chan_multiSF_5", "chan_multiSF_6", "chan_multiSF_7" };

fn suffixed(comptime suffix: []const u8) [channel_names.len][]const u8 {
    var out: [channel_names.len][]const u8 = undefined;
    for (channel_names, 0..) |n, i| out[i] = n ++ suffix;
    return out;
}

const radio_fields = suffixed(".radio");
const if_fields = suffixed(".if");

fn nameIndex(field: []const u8) usize {
    for (channel_names, 0..) |n, i| if (std.mem.eql(u8, n, field)) return i;
    unreachable;
}

fn radioField(field: []const u8) []const u8 {
    return radio_fields[nameIndex(field)];
}

fn ifField(field: []const u8) []const u8 {
    return if_fields[nameIndex(field)];
}

fn encodeChannel(e: *Enc, field: []const u8, channel: ?Channel) Enc.Fail!void {
    try e.key(field);
    try e.open();
    if (channel) |ch| try channelFields(e, field, ch) else try e.boolean("enable", false);
    try e.close();
}

fn encodeLoraChannel(e: *Enc, channel: ?LoraChannel) Enc.Fail!void {
    try e.key("chan_Lora_std");
    try e.open();
    if (channel) |l| {
        try channelFields(e, "chan_Lora_std", l.channel);
        try e.need("chan_Lora_std.bandwidth", "expected 125000, 250000 or 500000 Hz", l.bandwidth_hz == 125000 or l.bandwidth_hz == 250000 or l.bandwidth_hz == 500000);
        try e.validInt("chan_Lora_std.spread_factor", 7, 12, l.spreading_factor);
        try e.int("bandwidth", l.bandwidth_hz);
        try e.int("spread_factor", l.spreading_factor);
    } else try e.boolean("enable", false);
    try e.close();
}

fn encodeConcentrator(e: *Enc, conf: Sx1301Conf) Enc.Fail!void {
    try e.need("sx1301_conf", "expected eight multi-SF channels", conf.chan_multi_sf.len == 8);
    try e.open();
    try encodeRadio(e, "radio_0", conf.radio_0);
    try encodeRadio(e, "radio_1", conf.radio_1);
    try encodeChannel(e, "chan_FSK", conf.chan_fsk);
    try encodeLoraChannel(e, conf.chan_lora_std);
    for (conf.chan_multi_sf, 0..) |ch, i| try encodeChannel(e, channel_names[2 + i], ch);
    try e.close();
}

fn encodeBeacon(e: *Enc, beacon: Beacon) Enc.Fail!void {
    try e.validInt("bcning.DR", 0, 15, beacon.dr);
    const time, const specific, const length = beacon.layout;
    try e.need("bcning.layout", "expected ordered offsets within the PDU", time >= 0 and time < specific and specific < length and length <= Phy.max_phy_payload_bytes);
    try e.need("bcning.freqs", "expected at least one frequency", beacon.freqs.len != 0);
    for (beacon.freqs) |f| try e.validFreq("bcning.freqs", f);
    try e.key("bcning");
    try e.open();
    try e.int("DR", beacon.dr);
    try e.key("layout");
    try e.ints(&beacon.layout);
    try e.key("freqs");
    try e.ints(beacon.freqs);
    try e.close();
}

fn writeUint64(w: *Writer, n: u64) Writer.Error!void {
    try w.print("{d}", .{n});
}

fn routerConfigBody(e: *Enc, o: RouterConfigOptions) Enc.Fail!void {
    const low, const high = o.freq_range;
    try e.validFreq("freq_range", low);
    try e.validFreq("freq_range", high);
    try e.need("freq_range", "expected ordered bounds", low <= high);
    try e.need("DRs", "expected 16 entries", o.data_rates.len == 16);
    try e.need("sx1301_conf", "expected at least one concentrator", o.concentrators.len != 0);
    try e.need("region", "expected a region name", if (o.region) |r| r.len != 0 else true);
    try e.need("max_eirp", "expected finite number", if (o.max_eirp) |x| std.math.isFinite(x) else true);
    for (o.net_ids orelse &.{}) |id| try e.validInt("NetID", 0, 0xffffff, id);
    try e.open();
    try e.string("msgtype", "router_config");
    try e.key("NetID");
    if (o.net_ids) |ids| try e.ints(ids) else try e.w.writeAll("null");
    try e.key("JoinEui");
    if (o.join_eui_ranges) |ranges| {
        try e.w.writeByte('[');
        for (ranges, 0..) |r, i| {
            try e.need("JoinEui", "expected ordered unsigned EUI bounds", r[0] <= r[1]);
            if (i != 0) try e.w.writeByte(',');
            try e.w.print("[{d},{d}]", .{ r[0], r[1] });
        }
        try e.w.writeByte(']');
    } else try e.w.writeAll("null");
    // Validation order as OCaml: rates, then concentrators, then beacon.
    for (o.data_rates) |rate| {
        var discard: Writer.Discarding = .init(&.{});
        var probe: Enc = .{ .w = &discard.writer };
        encodeRate(&probe, rate) catch |err| {
            e.failure = probe.failure;
            return err;
        };
    }
    var buf: [32]u8 = undefined;
    try e.string("hwspec", std.fmt.bufPrint(&buf, "sx1301/{d}", .{o.concentrators.len}) catch unreachable);
    try e.key("freq_range");
    try e.ints(&.{ low, high });
    try e.key("DRs");
    try e.w.writeByte('[');
    for (o.data_rates, 0..) |rate, i| {
        if (i != 0) try e.w.writeByte(',');
        try encodeRate(e, rate);
    }
    try e.w.writeByte(']');
    try e.key("sx1301_conf");
    try e.w.writeByte('[');
    for (o.concentrators, 0..) |conf, i| {
        if (i != 0) try e.w.writeByte(',');
        try encodeConcentrator(e, conf);
    }
    try e.w.writeByte(']');
    if (o.region) |r| try e.string("region", r);
    if (o.max_eirp) |x| {
        try e.key("max_eirp");
        yojson.writeFloat(e.w, x) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NonStandardFloat => unreachable, // checked finite
        };
    }
    if (o.beacon) |b| try encodeBeacon(e, b);
    if (o.nocca) |b| try e.boolean("nocca", b);
    if (o.nodc) |b| try e.boolean("nodc", b);
    if (o.nodwell) |b| try e.boolean("nodwell", b);
    try e.close();
}

fn run(gpa: Allocator, ctx: anytype, comptime body: fn (*Enc, @TypeOf(ctx)) Enc.Fail!void) Allocator.Error!Result([]u8, DecodeError) {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var e: Enc = .{ .w = &out.writer };
    body(&e, ctx) catch |err| switch (err) {
        error.Invalid => return .{ .err = e.failure.? },
        error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .ok = try out.toOwnedSlice() };
}

fn mapResult(comptime T: type, r: Result([]u8, DecodeError)) Result(T, DecodeError) {
    return switch (r) {
        .ok => |json| .{ .ok = .{ .json = json } },
        .err => |e| .{ .err = e },
    };
}

/// Derives `hwspec` from the number of concentrator configurations. Supply
/// exactly 16 data rates. EUI ranges use unsigned ordering. Omitted filters
/// encode as JSON null, the Station representation for disabled filters.
pub fn routerConfig(gpa: Allocator, options: RouterConfigOptions) Allocator.Error!Result(RouterConfig, DecodeError) {
    return mapResult(RouterConfig, try run(gpa, options, routerConfigBody));
}

pub const RxWindow = struct { dr: i64, freq: i64 };

pub const RxWindows = union(enum) {
    rx1: RxWindow,
    rx2: RxWindow,
    rx1_and_rx2: [2]RxWindow,
};

pub const DownlinkTiming = union(enum) {
    class_a: struct { rx_delay: i64, windows: RxWindows, xtime: i64, rctx: i64 },
    class_c_reply: struct { rx_delay: i64, rx1: RxWindow, rx2: RxWindow, xtime: i64, rctx: i64 },
    class_c: struct { rx2: RxWindow, rctx: ?i64 },
    class_b: struct { window: RxWindow, gpstime: i64, rctx: ?i64 },
};

/// An encoded `dnmsg` (owned JSON bytes).
pub const Dnmsg = struct {
    json: []const u8,

    pub fn deinit(self: Dnmsg, gpa: Allocator) void {
        gpa.free(self.json);
    }
};

fn encodeWindow(e: *Enc, comptime prefix: []const u8, window: RxWindow) Enc.Fail!void {
    try e.validInt(prefix ++ "DR", 0, 15, window.dr);
    try e.validFreq(prefix ++ "Freq", window.freq);
}

fn writeWindow(e: *Enc, comptime prefix: []const u8, window: RxWindow) Enc.Fail!void {
    try e.int(prefix ++ "DR", window.dr);
    try e.int(prefix ++ "Freq", window.freq);
}

fn encodeReply(e: *Enc, device_class: i64, rx_delay: i64, windows: RxWindows, xtime: i64, rctx: i64) Enc.Fail!void {
    try e.validInt("RxDelay", 0, 15, rx_delay);
    switch (windows) {
        .rx1 => |w| try encodeWindow(e, "RX1", w),
        .rx2 => |w| try encodeWindow(e, "RX2", w),
        .rx1_and_rx2 => |ws| {
            try encodeWindow(e, "RX1", ws[0]);
            try encodeWindow(e, "RX2", ws[1]);
        },
    }
    try e.int("dC", device_class);
    try e.int("RxDelay", rx_delay);
    try e.int("xtime", xtime);
    try e.int("rctx", rctx);
    switch (windows) {
        .rx1 => |w| try writeWindow(e, "RX1", w),
        .rx2 => |w| try writeWindow(e, "RX2", w),
        .rx1_and_rx2 => |ws| {
            try writeWindow(e, "RX1", ws[0]);
            try writeWindow(e, "RX2", ws[1]);
        },
    }
}

/// Validates the timing first (OCaml encodes it before building the
/// message), then writes its fields.
fn validateTiming(e: *Enc, timing: DownlinkTiming) Enc.Fail!void {
    var discard: Writer.Discarding = .init(&.{});
    var probe: Enc = .{ .w = &discard.writer };
    writeTiming(&probe, timing) catch |err| {
        e.failure = probe.failure;
        return err;
    };
}

fn writeTiming(e: *Enc, timing: DownlinkTiming) Enc.Fail!void {
    switch (timing) {
        .class_a => |t| try encodeReply(e, 0, t.rx_delay, t.windows, t.xtime, t.rctx),
        .class_c_reply => |t| try encodeReply(e, 2, t.rx_delay, .{ .rx1_and_rx2 = .{ t.rx1, t.rx2 } }, t.xtime, t.rctx),
        .class_c => |t| {
            try encodeWindow(e, "RX2", t.rx2);
            try e.int("dC", 2);
            try writeWindow(e, "RX2", t.rx2);
            if (t.rctx) |r| try e.int("rctx", r);
        },
        .class_b => |t| {
            try e.need("gpstime", "expected positive GPS time", t.gpstime > 0);
            try encodeWindow(e, "", t.window);
            try e.int("dC", 1);
            try e.int("gpstime", t.gpstime);
            try writeWindow(e, "", t.window);
            if (t.rctx) |r| try e.int("rctx", r);
        },
    }
}

const hex_upper = "0123456789ABCDEF";

fn writeHex(w: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |b| {
        try w.writeByte(hex_upper[b >> 4]);
        try w.writeByte(hex_upper[b & 15]);
    }
}

/// `format_eui`: "FF-01-02-03-04-05-06-07".
pub fn formatEui(n: u64) [23]u8 {
    var out: [23]u8 = undefined;
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, n, .big);
    for (bytes, 0..) |b, i| {
        out[3 * i] = hex_upper[b >> 4];
        out[3 * i + 1] = hex_upper[b & 15];
        if (i < 7) out[3 * i + 2] = '-';
    }
    return out;
}

const DnmsgArgs = struct { dev_eui: u64, diid: i64, priority: i64, timing: DownlinkTiming, pdu: []const u8 };

fn dnmsgBody(e: *Enc, a: DnmsgArgs) Enc.Fail!void {
    try e.need("DevEui", "zero is reserved", a.dev_eui != 0);
    try e.validInt("priority", 0, 255, a.priority);
    try e.validInt("pdu", 1, Phy.max_phy_payload_bytes, @intCast(a.pdu.len));
    try validateTiming(e, a.timing);
    try e.open();
    try e.string("msgtype", "dnmsg");
    const eui = formatEui(a.dev_eui);
    try e.string("DevEui", &eui);
    try e.int("diid", a.diid);
    try e.key("pdu");
    try e.w.writeByte('"');
    try writeHex(e.w, a.pdu);
    try e.w.writeByte('"');
    try e.int("priority", a.priority);
    try writeTiming(e, a.timing);
    try e.close();
}

/// Takes the raw radio bytes, 1–255 bytes. The encoder renders them as hex.
pub fn dnmsg(gpa: Allocator, dev_eui: u64, diid: i64, priority: i64, timing: DownlinkTiming, pdu: []const u8) Allocator.Error!Result(Dnmsg, DecodeError) {
    return mapResult(Dnmsg, try run(gpa, DnmsgArgs{ .dev_eui = dev_eui, .diid = diid, .priority = priority, .timing = timing, .pdu = pdu }, dnmsgBody));
}

pub const RouterInfoResponse = union(enum) {
    router_endpoint: struct { router: u64, muxs: u64, uri: []const u8 },
    router_error: struct { router: u64, @"error": []const u8 },
};

pub const TimesyncResponse = struct { txtime: i64, gpstime: i64 };

pub fn timesyncResponse(txtime: i64, gpstime: i64) Result(TimesyncResponse, DecodeError) {
    if (check("gpstime", "expected nonnegative GPS time", gpstime >= 0)) |e| return .{ .err = e };
    return .{ .ok = .{ .txtime = txtime, .gpstime = gpstime } };
}

pub const Outgoing = union(enum) {
    router_config: RouterConfig,
    dnmsg: Dnmsg,
    timesync_response: TimesyncResponse,
    router_info: RouterInfoResponse,
};

fn writeId6(w: *Writer, n: u64) Writer.Error!void {
    try w.print("\"{x}:{x}:{x}:{x}\"", .{ n >> 48, (n >> 32) & 0xffff, (n >> 16) & 0xffff, n & 0xffff });
}

/// Discovery replies have no `msgtype`. Reply GPS time and endpoint URI are
/// supplied by the caller.
pub fn writeServerMessage(w: *Writer, outgoing: Outgoing) Writer.Error!void {
    switch (outgoing) {
        .router_config => |c| try w.writeAll(c.json),
        .dnmsg => |d| try w.writeAll(d.json),
        .timesync_response => |t| try w.print("{{\"msgtype\":\"timesync\",\"txtime\":{d},\"gpstime\":{d}}}", .{ t.txtime, t.gpstime }),
        .router_info => |r| {
            try w.writeAll("{\"router\":");
            switch (r) {
                .router_endpoint => |e| {
                    try writeId6(w, e.router);
                    try w.writeAll(",\"muxs\":");
                    try writeId6(w, e.muxs);
                    try w.writeAll(",\"uri\":");
                    try yojson.writeString(w, e.uri);
                },
                .router_error => |e| {
                    try writeId6(w, e.router);
                    try w.writeAll(",\"error\":");
                    try yojson.writeString(w, e.@"error");
                },
            }
            try w.writeByte('}');
        },
    }
}

/// `encode_server_message`, owned by the caller.
pub fn encodeServerMessage(gpa: Allocator, outgoing: Outgoing) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    writeServerMessage(&out.writer, outgoing) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// PORT STATUS
// source: lib/basic_station/basic_station.ml (+ .mli)
// status: complete
// divergences: decoders take an arena and `limits` explicitly (OCaml
//   `?limits` → pass `default_limits`); EUIs are `u64` bit patterns
//   (OCaml signed int64 of the same bits); `router_config` and `dnmsg`
//   hold their encoded JSON (OCaml keeps a Yojson tree) and are freed
//   with `deinit`; encoders write JSON directly in Yojson's byte format;
//   `updf_to_phy_payload` writes into a caller buffer; ints are `i64`.
