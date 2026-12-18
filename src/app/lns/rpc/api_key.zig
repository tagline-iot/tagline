//! The bearer token format `tgl_<id>_<secret>` (ADR-0006 §10.5,
//! `tenancy.thrift` `CreatedApiKey.secret`). `<id>` is the key's
//! `ResourceId` (it contains no '_') and `<secret>` is 64 lowercase hex
//! digits encoding 32 random bytes. Pure; never fails on presented tokens.
//! OCaml `lib/lns_rpc/api_key.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ResourceId = @import("../domain.zig").ResourceId;

/// A syntactically valid token. `token` is the whole credential: never
/// log, print or echo it.
pub const ApiKey = struct {
    id: ResourceId,
    token: []const u8,
};

pub const secret_bytes = 32;
const prefix = "tgl_";
const secret_length = 2 * secret_bytes;
/// "tgl_", a 63-character ID, '_' and 64 digits.
pub const max_length = prefix.len + 63 + 1 + secret_length;

fn lowerHex(ch: u8) bool {
    return (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
}

/// Accept exactly the format above. The result borrows `token`.
pub fn parse(token: []const u8) ?ApiKey {
    if (token.len > max_length or !std.mem.startsWith(u8, token, prefix)) return null;
    if (token.len < secret_length + 1 + prefix.len + 1) return null;
    const secret_start = token.len - secret_length;
    if (token[secret_start - 1] != '_') return null;
    for (token[secret_start..]) |ch| if (!lowerHex(ch)) return null;
    const id = ResourceId.ofString(token[prefix.len .. secret_start - 1]) catch return null;
    return .{ .id = id, .token = token };
}

/// The non-secret "tgl_<id>" stored as `api_keys.key_prefix`.
pub fn keyPrefix(arena: Allocator, id: ResourceId) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ prefix, id.toString() });
}

/// A fresh token for the key ID. `random.bytes(arena, n)` must return `n`
/// bytes from a cryptographically secure source; a short result is
/// `error.InvalidArgument`.
pub fn generate(arena: Allocator, random: anytype, id: ResourceId) (Allocator.Error || error{InvalidArgument})!ApiKey {
    const raw = try random.bytes(arena, secret_bytes);
    if (raw.len != secret_bytes) return error.InvalidArgument;
    const hex = std.fmt.bytesToHex(raw[0..secret_bytes].*, .lower);
    const token = try std.mem.concat(arena, u8, &.{ try keyPrefix(arena, id), "_", &hex });
    return .{ .id = id, .token = token };
}

/// The raw SHA-256 of a presented credential: the verification-cache key.
pub fn fingerprint(token: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &out, .{});
    return out;
}

// PORT STATUS
// source: lib/lns_rpc/api_key.ml (+ .mli)
// todos: 0    confidence: high
// note: `random : int -> string` → a value with `bytes(arena, n)` (as
//       `store.cursorKey`); `Invalid_argument` → `error.InvalidArgument`
