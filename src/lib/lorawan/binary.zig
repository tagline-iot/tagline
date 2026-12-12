const std = @import("std");

pub const Error = error{ Truncated, InvalidValue, Overflow };

pub fn readU8(bytes: []const u8, offset: usize) Error!u8 {
    if (offset >= bytes.len) return error.Truncated;
    return bytes[offset];
}

pub fn u16le(bytes: []const u8, offset: usize) Error!u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return error.Truncated;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

pub fn u24le(bytes: []const u8, offset: usize) Error!u24 {
    if (offset > bytes.len or bytes.len - offset < 3) return error.Truncated;
    return @as(u24, bytes[offset]) | (@as(u24, bytes[offset + 1]) << 8) | (@as(u24, bytes[offset + 2]) << 16);
}

pub fn u32le(bytes: []const u8, offset: usize) Error!u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.Truncated;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

pub fn putU8(out: []u8, value: u8) Error!void {
    if (out.len < 1) return error.Truncated;
    out[0] = value;
}

pub fn putU16le(out: []u8, value: u16) Error!void {
    if (out.len < 2) return error.Truncated;
    std.mem.writeInt(u16, out[0..2], value, .little);
}

pub fn putU24le(out: []u8, value: u24) Error!void {
    if (out.len < 3) return error.Truncated;
    out[0] = @truncate(value);
    out[1] = @truncate(value >> 8);
    out[2] = @truncate(value >> 16);
}

pub fn putU32le(out: []u8, value: u32) Error!void {
    if (out.len < 4) return error.Truncated;
    std.mem.writeInt(u32, out[0..4], value, .little);
}

pub fn extractBits(byte: u8, start: u3, count: u4) Error!u8 {
    if (count == 0 or count > 8 or @as(u4, start) + count > 8) return error.InvalidValue;
    return (byte >> start) & (@as(u8, 0xff) >> @intCast(8 - count));
}

pub const Mhdr = struct { mtype_id: u3, rfu: u3, major: u2 };

pub fn parseMhdr(byte: u8) Mhdr {
    return .{ .mtype_id = @truncate(byte >> 5), .rfu = @truncate((byte >> 2) & 7), .major = @truncate(byte & 3) };
}

pub fn encodeMhdr(mtype_id: u3, major: u2, rfu: u3) u8 {
    return (@as(u8, mtype_id) << 5) | (@as(u8, rfu) << 2) | @as(u8, major);
}

pub const FCtrl = struct { adr: bool, ack: bool, fopts_len: u4, fpending: bool = false, adrackreq: bool = false, class_b: bool = false };

pub fn parseFctrl(byte: u8, downlink: bool) FCtrl {
    return .{ .adr = byte & 0x80 != 0, .ack = byte & 0x20 != 0, .fopts_len = @truncate(byte & 0x0f), .fpending = downlink and byte & 0x10 != 0, .adrackreq = !downlink and byte & 0x40 != 0, .class_b = !downlink and byte & 0x10 != 0 };
}

pub fn encodeFctrl(value: FCtrl, downlink: bool) u8 {
    var result: u8 = if (value.adr) 0x80 else 0;
    result |= if (value.ack) 0x20 else 0;
    result |= @as(u8, value.fopts_len);
    if (downlink) result |= if (value.fpending) 0x10 else 0 else {
        result |= if (value.adrackreq) 0x40 else 0;
        result |= if (value.class_b) 0x10 else 0;
    }
    return result;
}
