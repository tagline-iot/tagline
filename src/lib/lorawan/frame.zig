const binary = @import("binary.zig");

pub const Error = binary.Error || error{ InvalidArgument, PayloadTooShort, UnsupportedMajorVersion, InvalidJoinRequestLength, InvalidJoinAcceptLength, DataPayloadTooShort, TruncatedFopts, Fport0WithFopts, InvalidMtype, MissingDevAddr, FoptsTooLong, InvalidMicLength, OutputTooSmall };

pub const MType = enum(u3) { join_request, join_accept, unconfirmed_data_up, unconfirmed_data_down, confirmed_data_up, confirmed_data_down, rejoin_request, proprietary };
pub const Parsed = struct {
    raw: []const u8,
    mhdr: u8,
    mtype: MType,
    major: u2,
    rfu: u3,
    mic: []const u8,
    mac_payload: []const u8,
    join_eui_le: ?[]const u8 = null,
    dev_eui_le: ?[]const u8 = null,
    dev_nonce: ?u16 = null,
    encrypted_body: ?[]const u8 = null,
    dev_addr: ?u32 = null,
    dev_addr_bytes: ?[]const u8 = null,
    fctrl: ?u8 = null,
    fcnt16: ?u16 = null,
    fopts: []const u8 = "",
    fport: ?u8 = null,
    frm_payload: []const u8 = "",
};

pub fn parsePhyPayload(payload: []const u8) Error!Parsed {
    if (payload.len < 5) return error.PayloadTooShort;
    const mhdr = payload[0];
    const info = binary.parseMhdr(mhdr);
    if (info.major != 0) return error.UnsupportedMajorVersion;
    const mtype: MType = @fromBackingInt(@intCast(info.mtype_id));
    var result = Parsed{ .raw = payload, .mhdr = mhdr, .mtype = mtype, .major = info.major, .rfu = info.rfu, .mic = payload[payload.len - 4 ..], .mac_payload = payload[1 .. payload.len - 4] };
    switch (mtype) {
        .join_request => {
            if (payload.len != 23) return error.InvalidJoinRequestLength;
            result.join_eui_le = payload[1..9];
            result.dev_eui_le = payload[9..17];
            result.dev_nonce = try binary.u16le(payload, 17);
        },
        .join_accept => {
            if (payload.len != 17 and payload.len != 33) return error.InvalidJoinAcceptLength;
            result.encrypted_body = payload[1..];
        },
        .unconfirmed_data_up, .unconfirmed_data_down, .confirmed_data_up, .confirmed_data_down => {
            if (payload.len < 12) return error.DataPayloadTooShort;
            result.dev_addr = try binary.u32le(payload, 1);
            result.dev_addr_bytes = payload[1..5];
            result.fctrl = payload[5];
            result.fcnt16 = try binary.u16le(payload, 6);
            const down = mtype == .unconfirmed_data_down or mtype == .confirmed_data_down;
            const fopts_len = binary.parseFctrl(payload[5], down).fopts_len;
            if (payload.len < 12 + @as(usize, fopts_len)) return error.TruncatedFopts;
            result.fopts = payload[8 .. 8 + fopts_len];
            const offset = 8 + fopts_len;
            if (payload.len > 12 + @as(usize, fopts_len)) {
                result.fport = payload[offset];
                result.frm_payload = payload[offset + 1 .. payload.len - 4];
                if (result.fport.? == 0 and fopts_len != 0) return error.Fport0WithFopts;
            }
        },
        else => {},
    }
    return result;
}

pub const Build = struct { mtype_id: u3, dev_addr: u32, fcnt16: u16 = 0, fopts: []const u8 = "", fport: ?u8 = null, frm_payload: []const u8 = "", adr: bool = false, ack: bool = false, fpending: bool = false, adrackreq: bool = false, class_b: bool = false, major: u2 = 0, rfu: u3 = 0 };

pub fn buildDataPayload(out: []u8, fields: Build, mic: ?*const [4]u8) Error!usize {
    if (fields.mtype_id < 2 or fields.mtype_id > 5) return error.InvalidMtype;
    if (fields.fopts.len > 15) return error.FoptsTooLong;
    if (fields.fport == 0 and fields.fopts.len != 0) return error.Fport0WithFopts;
    var needed: usize = 8 + fields.fopts.len;
    if (fields.fport != null) needed += 1 + fields.frm_payload.len;
    if (mic != null) needed += 4;
    if (out.len < needed) return error.OutputTooSmall;
    const down = fields.mtype_id == 3 or fields.mtype_id == 5;
    out[0] = binary.encodeMhdr(fields.mtype_id, fields.major, fields.rfu);
    try binary.putU32le(out[1..], fields.dev_addr);
    out[5] = binary.encodeFctrl(.{ .adr = fields.adr, .ack = fields.ack, .fopts_len = @truncate(fields.fopts.len), .fpending = fields.fpending, .adrackreq = fields.adrackreq, .class_b = fields.class_b }, down);
    try binary.putU16le(out[6..], fields.fcnt16);
    @memcpy(out[8 .. 8 + fields.fopts.len], fields.fopts);
    var offset: usize = 8 + fields.fopts.len;
    if (fields.fport) |port| {
        out[offset] = port;
        offset += 1;
        @memcpy(out[offset .. offset + fields.frm_payload.len], fields.frm_payload);
        offset += fields.frm_payload.len;
    }
    if (mic) |value| {
        @memcpy(out[offset..][0..4], value);
        offset += 4;
    }
    return offset;
}

test "data frame rejects fport zero with FOpts without publishing output" {
    var out: [32]u8 = @splat(0xaa);
    try @import("std").testing.expectError(error.Fport0WithFopts, buildDataPayload(&out, .{ .mtype_id = 2, .dev_addr = 1, .fopts = "x", .fport = 0 }, null));
    try @import("std").testing.expectEqual(@as(u8, 0xaa), out[0]);
}
