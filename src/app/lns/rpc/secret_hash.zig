//! PBKDF2-HMAC-SHA-256 verifiers for API keys and user passwords
//! (ADR-0006 §10.5), in Pigeon's versioned format:
//!
//!   <scheme>$v=1$i=<iterations>$<base64 salt>$<base64 digest>
//!
//! with a 16-byte salt, a 32-byte digest and standard padded base64. Pure:
//! callers supply the salt and run `derive`, the expensive step, where they
//! choose (see `Derivation`). Nothing here logs or fails on stored input.
//! OCaml `lib/lns_rpc/secret_hash.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const b64 = std.base64.standard;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const Scheme = enum {
    /// "pgl-api-key-pbkdf2-sha256".
    api_key,
    /// "tgl-password-pbkdf2-sha256".
    password,

    pub fn name(self: Scheme) []const u8 {
        return switch (self) {
            .api_key => "pgl-api-key-pbkdf2-sha256",
            .password => "tgl-password-pbkdf2-sha256",
        };
    }
};

/// Pigeon's ITERATIONS.
pub const default_iterations: u32 = 600_000;
/// Stored verifiers with more iterations are rejected, bounding the work a
/// corrupt row can cause.
pub const max_iterations: u32 = 10_000_000;
pub const salt_bytes = 16;
/// One SHA-256 block of PBKDF2 output.
pub const digest_bytes = 32;
const version = "v=1";

fn checkIterations(iterations: i64) error{InvalidArgument}!u32 {
    if (iterations < 1 or iterations > max_iterations) return error.InvalidArgument;
    return @intCast(iterations);
}

/// The 32-byte PBKDF2-HMAC-SHA-256 of `secret`. `error.InvalidArgument`
/// unless 1 <= iterations <= max_iterations.
pub fn derive(iterations: i64, salt: []const u8, secret: []const u8) error{InvalidArgument}![digest_bytes]u8 {
    const rounds = try checkIterations(iterations);
    var out: [digest_bytes]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&out, secret, salt, rounds, HmacSha256) catch unreachable;
    return out;
}

/// A parsed verifier.
pub const Verifier = struct {
    scheme: Scheme,
    iterations: u32,
    salt: [salt_bytes]u8,
    digest: [digest_bytes]u8,

    /// `error.InvalidArgument` for out-of-range iterations or a salt or
    /// digest of the wrong length.
    pub fn make(scheme: Scheme, iterations: i64, salt: []const u8, digest: []const u8) error{InvalidArgument}!Verifier {
        const rounds = try checkIterations(iterations);
        if (salt.len != salt_bytes or digest.len != digest_bytes) return error.InvalidArgument;
        return .{ .scheme = scheme, .iterations = rounds, .salt = salt[0..salt_bytes].*, .digest = digest[0..digest_bytes].* };
    }

    /// The stored text form.
    pub fn encode(self: *const Verifier, arena: Allocator) Allocator.Error![]const u8 {
        var salt: [b64.Encoder.calcSize(salt_bytes)]u8 = undefined;
        var digest: [b64.Encoder.calcSize(digest_bytes)]u8 = undefined;
        return std.fmt.allocPrint(arena, "{s}${s}$i={d}${s}${s}", .{
            self.scheme.name(),
            version,
            self.iterations,
            b64.Encoder.encode(&salt, &self.salt),
            b64.Encoder.encode(&digest, &self.digest),
        });
    }

    /// Constant-time comparison of a freshly derived digest with the
    /// stored one (Eqaf.equal).
    pub fn matches(self: *const Verifier, derived: []const u8) bool {
        if (derived.len != digest_bytes) return false;
        var diff: u8 = 0;
        for (self.digest, derived) |a, b| diff |= a ^ b;
        return diff == 0;
    }
};

/// 1..8 decimal digits without a leading zero.
fn decimal(text: []const u8) ?i64 {
    if (text.len < 1 or text.len > 8) return null;
    if (text.len > 1 and text[0] == '0') return null;
    var value: i64 = 0;
    for (text) |ch| {
        if (ch < '0' or ch > '9') return null;
        value = value * 10 + (ch - '0');
    }
    return value;
}

/// Canonical padded base64 of exactly `n` bytes.
fn base64(comptime n: usize, text: []const u8, out: *[n]u8) bool {
    const size = b64.Decoder.calcSizeForSlice(text) catch return false;
    if (size != n) return false;
    b64.Decoder.decode(out, text) catch return false;
    var again: [b64.Encoder.calcSize(n)]u8 = undefined;
    return std.mem.eql(u8, b64.Encoder.encode(&again, out), text);
}

/// Inverse of `encode` for `scheme`; null for any other text, another
/// scheme, another version, non-canonical iterations, or a salt or digest
/// of the wrong length.
pub fn parse(scheme: Scheme, text: []const u8) ?Verifier {
    var parts: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '$');
    while (it.next()) |part| : (count += 1) {
        if (count == parts.len) return null;
        parts[count] = part;
    }
    if (count != parts.len) return null;
    if (!std.mem.eql(u8, parts[0], scheme.name()) or !std.mem.eql(u8, parts[1], version)) return null;
    if (!std.mem.startsWith(u8, parts[2], "i=")) return null;
    const iterations = decimal(parts[2][2..]) orelse return null;
    var v: Verifier = .{ .scheme = scheme, .iterations = 0, .salt = undefined, .digest = undefined };
    if (!base64(salt_bytes, parts[3], &v.salt) or !base64(digest_bytes, parts[4], &v.digest)) return null;
    v.iterations = checkIterations(iterations) catch return null;
    return v;
}

// PORT STATUS
// source: lib/lns_rpc/secret_hash.ml (+ .mli)
// todos: 0    confidence: high
// note: `Pbkdf.pbkdf2 ~prf:SHA256` → std.crypto.pwhash.pbkdf2 + HmacSha256;
//       `Invalid_argument` → `error.InvalidArgument`
