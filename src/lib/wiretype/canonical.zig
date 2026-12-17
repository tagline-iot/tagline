//! Canonical JSON bytes and content identity for validated descriptors.
//!
//! Port of lib/wiretype/canonical.ml.

const std = @import("std");
const Schema = @import("schema.zig");

/// Canonical JSON without a trailing newline.
pub fn toString(schema: *const Schema) []const u8 {
    return schema.canonicalBytes();
}

/// "sha256:" followed by the lowercase SHA-256 hex digest.
pub fn contentHash(schema: *const Schema) [7 + 64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(toString(schema), &digest, .{});
    var out: [7 + 64]u8 = undefined;
    @memcpy(out[0..7], "sha256:");
    out[7..].* = std.fmt.bytesToHex(digest, .lower);
    return out;
}

// PORT STATUS
// source: lib/wiretype/canonical.ml (+ .mli)
// status: complete
// divergences: Digestif → std.crypto Sha256; the hash is a fixed array.
