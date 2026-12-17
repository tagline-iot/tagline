//! The first stdin line that hands a duplicated UDP socket to a Windows LNS
//! child (ADR-0020 §2.5).
//!
//! The launcher calls WSADuplicateSocketW for the child's process ID and
//! sends the resulting WSAPROTOCOL_INFOW bytes as
//! "tagline-socket-v1 " ++ lowercase hex, without a newline. With
//! --udp-listen-stdin, `cli lns serve` decodes that line before it treats
//! stdin as its stop signal. The bytes are opaque here. Pure; `decode` never
//! fails on input other than with a typed error.
//!
//! Port of lib/lns_launcher/socket_handoff.ml.

const std = @import("std");
const Result = @import("../../../lib/result.zig").Result;

pub const Error = enum {
    /// The line does not start with the version tag.
    missing_tag,
    /// No bytes after the tag.
    empty,
    /// More than `max_bytes` bytes after decoding.
    too_long,
    /// Odd length, or a character outside [0-9a-f].
    invalid_hex,

    pub fn message(self: Error) []const u8 {
        return switch (self) {
            .missing_tag => "socket handoff line has no version tag",
            .empty => "socket handoff line carries no bytes",
            .too_long => "socket handoff line is too long",
            .invalid_hex => "socket handoff line is not lowercase hex",
        };
    }
};

const tag = "tagline-socket-v1 ";

/// 1024: above sizeof(WSAPROTOCOL_INFOW) (628 bytes on x86_64).
pub const max_bytes = 1024;

/// Length of the longest valid line, without its newline.
pub const max_line_bytes = tag.len + 2 * max_bytes;

const digits = "0123456789abcdef";

/// The line for `bytes`, written into `out`. `error.InvalidArgument` if the
/// bytes are empty or exceed `max_bytes`.
pub fn encode(out: *[max_line_bytes]u8, bytes: []const u8) error{InvalidArgument}![]const u8 {
    if (bytes.len == 0 or bytes.len > max_bytes) return error.InvalidArgument;
    @memcpy(out[0..tag.len], tag);
    for (bytes, 0..) |b, i| {
        out[tag.len + 2 * i] = digits[b >> 4];
        out[tag.len + 2 * i + 1] = digits[b & 15];
    }
    return out[0 .. tag.len + 2 * bytes.len];
}

fn nibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// The bytes of `line`, written into `out`.
pub fn decode(out: *[max_bytes]u8, line: []const u8) Result([]const u8, Error) {
    if (!std.mem.startsWith(u8, line, tag)) return .{ .err = .missing_tag };
    const hex = line[tag.len..];
    if (hex.len == 0) return .{ .err = .empty };
    if (hex.len > 2 * max_bytes) return .{ .err = .too_long };
    if (hex.len % 2 != 0) return .{ .err = .invalid_hex };
    const n = hex.len / 2;
    for (0..n) |i| {
        const high = nibble(hex[2 * i]) orelse return .{ .err = .invalid_hex };
        const low = nibble(hex[2 * i + 1]) orelse return .{ .err = .invalid_hex };
        out[i] = (high << 4) | low;
    }
    return .{ .ok = out[0..n] };
}

// PORT STATUS
// source: lib/lns_launcher/socket_handoff.ml (+ .mli)
// status: complete
// divergences: encode/decode write into caller buffers sized by the bounds;
//   Invalid_argument → error.InvalidArgument.
