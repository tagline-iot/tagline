//! An AES-128 key.
//!
//! This file is the key type (OCaml `Key.t`). The bytes are secret: never
//! format or log a `Key`, and call `wipe` before releasing storage that held
//! one (LIFETIMES class VALUE+SECRET).

const std = @import("std");
const Result = @import("../../result.zig").Result;

const Key = @This();

/// Private: construct only through `ofString`.
bytes: [16]u8,

pub const Error = union(enum) {
    invalid_length: struct { length: usize },
};

/// Accepts exactly 16 bytes.
pub fn ofString(bytes: []const u8) Result(Key, Error) {
    if (bytes.len != 16) return .{ .err = .{ .invalid_length = .{ .length = bytes.len } } };
    return .{ .ok = .{ .bytes = bytes[0..16].* } };
}

/// Exposes the original secret bytes for cryptographic primitives and storage
/// adapters. Keep the result out of diagnostics.
pub fn unsafeBytes(self: *const Key) *const [16]u8 {
    return &self.bytes;
}

/// Zeroes the key in place (no OCaml counterpart: the GC never wiped it).
pub fn wipe(self: *Key) void {
    std.crypto.secureZero(u8, &self.bytes);
}

/// Refuse to print key material.
pub fn format(_: Key, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("<key>");
}

// PORT STATUS
// source: lib/lorawan_crypto/key.ml (+ .mli)
// todos: 0    confidence: high
// note: wipe/format are additions required by PORTING.md §7 (+SECRET)
