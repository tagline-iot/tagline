//! Server-side WebSocket framing as the Station transport uses it: a port of
//! `make_read_frame`/`read_frame`, `write_frame_to_buf` (server mode) and
//! `Frame.close` from the ocaml-websocket copy pinned by the source
//! (`_opam/lib/websocket/websocket.ml`, which refuses lengths with the top
//! bit set as "payload length overflow").
//!
//! The OCaml reader blocks on a buffered flow. `parse` is incremental over
//! the bytes received so far: a check that needs only the bytes already
//! present fails as soon as they arrive, in the same order. Unmasking is in
//! place.

const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    /// `Opcode.is_ctrl`.
    pub fn isControl(self: Opcode) bool {
        return @backingInt(self) > 7;
    }

    fn isReserved(self: Opcode) bool {
        return switch (self) {
            .continuation, .text, .binary, .close, .ping, .pong => false,
            _ => true,
        };
    }
};

pub const Frame = struct {
    opcode: Opcode,
    extension: u3 = 0,
    final: bool = true,
    /// Unmasked, borrowed from the parse buffer.
    content: []const u8,
};

/// `Protocol_error` reasons. `text` is the OCaml message.
pub const Failure = union(enum) {
    masked_from_server,
    unmasked_from_client,
    unsupported_extension,
    reserved_opcode: u4,
    fragmented_control_frame,
    control_frame_too_big,
    could_not_read_payload_length,
    payload_length_overflow,
    close_frame_with_one_byte_payload,
    frame_payload_too_big,
    could_not_read_mask,
    could_not_read_payload: usize,

    /// The close code the reader sends before failing (`fail_connection`),
    /// or null for a short read (`proto_error`).
    pub fn closeCode(self: Failure) ?u16 {
        return switch (self) {
            .could_not_read_payload_length, .could_not_read_mask, .could_not_read_payload => null,
            .frame_payload_too_big => 1009,
            else => 1002,
        };
    }

    pub fn format(self: Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .masked_from_server => try w.writeAll("masked frame from server"),
            .unmasked_from_client => try w.writeAll("unmasked frame from client"),
            .unsupported_extension => try w.writeAll("unsupported extension"),
            .reserved_opcode => |i| try w.print("reserved opcode {d}", .{i}),
            .fragmented_control_frame => try w.writeAll("fragmented control frame"),
            .control_frame_too_big => try w.writeAll("control frame too big"),
            .could_not_read_payload_length => try w.writeAll("could not read payload length"),
            .payload_length_overflow => try w.writeAll("payload length overflow"),
            .close_frame_with_one_byte_payload => try w.writeAll("close frame with a one-byte payload"),
            .frame_payload_too_big => try w.writeAll("frame payload too big"),
            .could_not_read_mask => try w.writeAll("could not read mask"),
            .could_not_read_payload => |n| try w.print("could not read payload (len={d})", .{n}),
        }
    }
};

pub const Parsed = union(enum) {
    /// More bytes are needed.
    partial,
    /// `End_of_file`: the stream ended before a frame header.
    eof,
    frame: struct { frame: Frame, consumed: usize },
    failed: Failure,
};

/// OCaml `max_int` (2^62 - 1): longer 64-bit lengths are refused.
const max_int: u64 = std.math.maxInt(i63);

/// Parses one client frame from the start of `buf`. `eof` says no more
/// bytes will arrive. `max_len` bounds the payload (1009 when exceeded).
pub fn parse(buf: []u8, eof: bool, max_len: ?usize) Parsed {
    if (buf.len < 2) return if (eof) .eof else .partial;
    const final = buf[0] & 0x80 != 0;
    const extension: u3 = @intCast((buf[0] >> 4) & 0x7);
    const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(buf[0]))));
    const masked = buf[1] & 0x80 != 0;
    const length7: usize = buf[1] & 0x7f;
    // RFC 6455 5.1: a client masks every frame (server mode).
    if (!masked) return .{ .failed = .unmasked_from_client };
    if (extension != 0) return .{ .failed = .unsupported_extension };
    if (opcode.isReserved()) return .{ .failed = .{ .reserved_opcode = @backingInt(opcode) } };
    if (opcode.isControl() and !final) return .{ .failed = .fragmented_control_frame };
    if (opcode.isControl() and length7 > 125) return .{ .failed = .control_frame_too_big };
    var offset: usize = 2;
    var payload_len: usize = length7;
    if (length7 == 126) {
        if (buf.len < 4) return if (eof) .{ .failed = .could_not_read_payload_length } else .partial;
        payload_len = std.mem.readInt(u16, buf[2..4], .big);
        offset = 4;
    } else if (length7 == 127) {
        if (buf.len < 10) return if (eof) .{ .failed = .could_not_read_payload_length } else .partial;
        const n = std.mem.readInt(u64, buf[2..10], .big);
        if (n > max_int) return .{ .failed = .payload_length_overflow };
        payload_len = std.math.cast(usize, n) orelse return .{ .failed = .frame_payload_too_big };
        offset = 10;
    }
    if (opcode == .close and payload_len == 1) return .{ .failed = .close_frame_with_one_byte_payload };
    if (max_len) |max| if (payload_len > max) return .{ .failed = .frame_payload_too_big };
    if (buf.len < offset + 4) return if (eof) .{ .failed = .could_not_read_mask } else .partial;
    const mask = buf[offset..][0..4].*;
    offset += 4;
    if (buf.len - offset < payload_len) return if (eof) .{ .failed = .{ .could_not_read_payload = payload_len } } else .partial;
    const payload = buf[offset..][0..payload_len];
    for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    return .{ .frame = .{
        .frame = .{ .opcode = opcode, .extension = extension, .final = final, .content = payload },
        .consumed = offset + payload_len,
    } };
}

/// `write_frame_to_buf ~mode:Server` for a final frame without extension.
pub fn appendFrame(out: *std.ArrayList(u8), gpa: std.mem.Allocator, opcode: Opcode, content: []const u8) std.mem.Allocator.Error!void {
    try out.append(gpa, 0x80 | @as(u8, @backingInt(opcode)));
    if (content.len < 126) {
        try out.append(gpa, @intCast(content.len));
    } else if (content.len < 1 << 16) {
        try out.append(gpa, 126);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(content.len))));
    } else {
        try out.append(gpa, 127);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u64, content.len)));
    }
    try out.appendSlice(gpa, content);
}

/// `Frame.close code`: the two-byte big-endian code.
pub fn closePayload(code: u16) [2]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(u16, code));
}

/// `valid_close`: empty, or a permitted code followed by valid UTF-8.
pub fn validClose(content: []const u8) bool {
    if (content.len == 0) return true;
    if (content.len < 2) return false;
    const code = std.mem.readInt(u16, content[0..2], .big);
    const permitted = switch (code) {
        1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014 => true,
        else => code >= 3000 and code <= 4999,
    };
    return permitted and std.unicode.utf8ValidateSlice(content[2..]);
}

/// `b64_encoded_sha1sum (key ^ websocket_uuid)`.
pub fn acceptKey(key: []const u8) [28]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

// PORT STATUS
// source: ocaml-websocket `read_frame`/`make_read_frame`/`write_frame_to_buf`
//   (as pinned in the source switch) and `valid_close` from
//   lib/basic_station_server/basic_station_server.ml
// status: complete (server mode only)
// divergences: incremental instead of blocking reads (see the module doc);
//   unmasking in place.
