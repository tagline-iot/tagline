const binary = @import("binary.zig");
const eui = @import("eui.zig");

pub const Error = binary.Error || error{ InvalidArgument, InvalidMtype, InvalidJoinRequestLength, InvalidJoinEui, InvalidDevEui, InvalidNonce, InvalidMicLength, InvalidCflistLength, UnknownCflistType, InvalidJoinAcceptBodyLength, MissingRequiredFields, OutputTooSmall };

pub const JoinRequest = struct { raw: []const u8, mhdr: u8, join_eui_le: []const u8, dev_eui_le: []const u8, dev_nonce: u16, mic: []const u8 };
pub fn parseJoinRequest(payload: []const u8) Error!JoinRequest {
    if (payload.len != 23) return error.InvalidJoinRequestLength;
    if (payload[0] >> 5 != 0) return error.InvalidMtype;
    return .{ .raw = payload, .mhdr = payload[0], .join_eui_le = payload[1..9], .dev_eui_le = payload[9..17], .dev_nonce = try binary.u16le(payload, 17), .mic = payload[19..23] };
}

pub fn buildJoinRequest(out: []u8, join_eui: []const u8, dev_eui: []const u8, dev_nonce: u16, mic: ?*const [4]u8) Error!usize {
    const length: usize = if (mic == null) 19 else 23;
    if (out.len < length) return error.OutputTooSmall;
    if (join_eui.len != 8 and join_eui.len != 16) return error.InvalidJoinEui;
    if (dev_eui.len != 8 and dev_eui.len != 16) return error.InvalidDevEui;
    out[0] = 0;
    if (join_eui.len == 8) @memcpy(out[1..9], join_eui) else eui.hexToWire(out[1..9], join_eui) catch return error.InvalidJoinEui;
    if (dev_eui.len == 8) @memcpy(out[9..17], dev_eui) else eui.hexToWire(out[9..17], dev_eui) catch return error.InvalidDevEui;
    try binary.putU16le(out[17..], dev_nonce);
    if (mic) |value| @memcpy(out[19..23], value);
    return length;
}

pub const Cflist = struct { cflist_type: u8, frequencies_hz: [5]u32 = @splat(0), raw: []const u8 = "" };
pub fn parseCflist(bytes: []const u8) Error!Cflist {
    if (bytes.len != 16) return error.InvalidCflistLength;
    if (bytes[15] == 1) return .{ .cflist_type = 1, .raw = bytes[0..15] };
    if (bytes[15] != 0) return error.UnknownCflistType;
    var result = Cflist{ .cflist_type = 0 };
    for (0..5) |i| result.frequencies_hz[i] = (try binary.u24le(bytes, i * 3)) * 100;
    return result;
}

pub const JoinAccept = struct { join_nonce: u24, net_id: u24, dev_addr: u32, dl_settings: u8, rx_delay: u8, rx1_dr_offset: u3, rx2_dr: u4, opt_neg: bool, cflist: ?Cflist = null };
pub fn parseJoinAcceptBody(body: []const u8) Error!JoinAccept {
    if (body.len != 12 and body.len != 28) return error.InvalidJoinAcceptBodyLength;
    const settings = body[10];
    var result = JoinAccept{ .join_nonce = try binary.u24le(body, 0), .net_id = try binary.u24le(body, 3), .dev_addr = try binary.u32le(body, 6), .dl_settings = settings, .rx_delay = body[11], .rx1_dr_offset = @truncate((settings >> 4) & 7), .rx2_dr = @truncate(settings & 15), .opt_neg = settings & 0x80 != 0 };
    if (body.len == 28) result.cflist = try parseCflist(body[12..]);
    return result;
}

pub const JoinAcceptBuild = struct { join_nonce: u24, net_id: u24, dev_addr: u32, rx1_dr_offset: u3 = 0, rx2_dr: u4 = 0, opt_neg: bool = false, rx_delay: u8 = 0, cflist: ?[16]u8 = null };
pub fn buildJoinAcceptBody(out: []u8, fields: JoinAcceptBuild) Error!usize {
    const length: usize = if (fields.cflist != null) 28 else 12;
    if (out.len < length) return error.OutputTooSmall;
    try binary.putU24le(out[0..], fields.join_nonce);
    try binary.putU24le(out[3..], fields.net_id);
    try binary.putU32le(out[6..], fields.dev_addr);
    out[10] = (if (fields.opt_neg) @as(u8, 0x80) else 0) | (@as(u8, fields.rx1_dr_offset) << 4) | fields.rx2_dr;
    out[11] = fields.rx_delay;
    if (fields.cflist) |list| @memcpy(out[12..28], &list);
    return length;
}
