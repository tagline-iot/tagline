//! The immutable identity of a pinned payload schema (ADR-0007 §8).
//!
//! Port of lib/lns_domain/payload_schema_ref.ml. `schema_id` borrows the
//! input (or the schema, for `ofSchema`); the content hash is stored inline.

const std = @import("std");
const wiretype = @import("../../../lib/wiretype.zig");
const text = @import("identifier_text.zig");

pub const Error = error{ InvalidSchemaId, InvalidVersion, InvalidContentHash };

const hash_prefix = "sha256:";
pub const ContentHash = [hash_prefix.len + 64]u8;

const PayloadSchemaRef = @This();

schema_id: []const u8,
version: i64,
content_hash: ContentHash,

fn isAlphanumeric(c: u8) bool {
    return (c >= 'a' and c <= 'z') or text.isDigit(c);
}

fn validId(id: []const u8) bool {
    if (id.len < 1 or id.len > 128 or !isAlphanumeric(id[0])) return false;
    for (id) |c| switch (c) {
        '.', '_', '-' => {},
        else => if (!isAlphanumeric(c)) return false,
    };
    return true;
}

fn validHash(hash: []const u8) bool {
    if (hash.len != hash_prefix.len + 64 or !std.mem.startsWith(u8, hash, hash_prefix)) return false;
    for (hash[hash_prefix.len..]) |c| switch (c) {
        'a'...'f' => {},
        else => if (!text.isDigit(c)) return false,
    };
    return true;
}

/// The ID starts with an ASCII lowercase letter or digit and contains at
/// most 128 ASCII lowercase letters, digits, dots, underscores or hyphens.
/// The version is positive and the hash is `sha256:` followed by 64
/// lowercase hexadecimal digits.
pub fn make(schema_id: []const u8, version: i64, content_hash: []const u8) Error!PayloadSchemaRef {
    if (!validId(schema_id)) return error.InvalidSchemaId;
    if (version < 1) return error.InvalidVersion;
    if (!validHash(content_hash)) return error.InvalidContentHash;
    return .{ .schema_id = schema_id, .version = version, .content_hash = content_hash[0..@sizeOf(ContentHash)].* };
}

/// Pins a validated descriptor using its canonical content hash.
pub fn ofSchema(schema: *const wiretype.Schema) PayloadSchemaRef {
    return .{
        .schema_id = schema.document.id,
        .version = schema.document.version,
        .content_hash = wiretype.Canonical.contentHash(schema),
    };
}

pub fn eql(a: PayloadSchemaRef, b: PayloadSchemaRef) bool {
    return std.mem.eql(u8, a.schema_id, b.schema_id) and a.version == b.version and
        std.mem.eql(u8, &a.content_hash, &b.content_hash);
}

// PORT STATUS
// source: lib/lns_domain/payload_schema_ref.ml (+ .mli)
// status: complete
// divergences: the `private` record is a plain struct; `schema_id` borrows;
//   the hash is a fixed array.
