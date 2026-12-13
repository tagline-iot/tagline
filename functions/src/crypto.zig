//! Cryptography for functions (`tagline:crypto`): hashes, HMAC,
//! constant-time comparison, password hashing, and the signature algorithms
//! JSON Web Tokens use, with keys given as JSON Web Keys (RFC 7517).
//!
//! Everything here is pure: callers supply randomness where it is needed,
//! so the module can be tested with fixed vectors. All algorithms come from
//! the Zig standard library.

const std = @import("std");
const crypto = std.crypto;

pub const Hash = enum { sha1, sha256, sha384, sha512 };

pub const max_digest_length = 64;

pub fn digest(hash: Hash, data: []const u8, out: *[max_digest_length]u8) []u8 {
    switch (hash) {
        inline else => |tag| {
            const H = HashType(tag);
            H.hash(data, out[0..H.digest_length], .{});
            return out[0..H.digest_length];
        },
    }
}

pub fn hmac(hash: Hash, key: []const u8, data: []const u8, out: *[max_digest_length]u8) []u8 {
    switch (hash) {
        inline else => |tag| {
            const M = crypto.auth.hmac.Hmac(HashType(tag));
            M.create(out[0..M.mac_length], data, key);
            return out[0..M.mac_length];
        },
    }
}

fn HashType(comptime hash: Hash) type {
    return switch (hash) {
        .sha1 => crypto.hash.Sha1,
        .sha256 => crypto.hash.sha2.Sha256,
        .sha384 => crypto.hash.sha2.Sha384,
        .sha512 => crypto.hash.sha2.Sha512,
    };
}

/// Compares in time that depends only on the length. Different lengths are
/// unequal (and the length is not secret).
pub fn timingSafeEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var difference: u8 = 0;
    for (a, b) |x, y| difference |= x ^ y;
    std.mem.doNotOptimizeAway(&difference);
    return difference == 0;
}

// --- passwords -----------------------------------------------------------------

/// Argon2id with the OWASP baseline: 19 MiB, 2 passes, 1 lane.
pub const password_params = crypto.pwhash.argon2.Params{ .t = 2, .m = 19 * 1024, .p = 1 };
pub const max_password_bytes = 4096;
/// A PHC string, `$argon2id$v=19$m=...,t=...,p=...$salt$hash`, fits.
pub const max_password_hash_bytes = 128;

pub const PasswordError = error{ OutOfMemory, PasswordTooLong, InvalidHash };

pub fn hashPassword(allocator: std.mem.Allocator, password: []const u8, out: *[max_password_hash_bytes]u8) PasswordError![]const u8 {
    if (password.len > max_password_bytes) return error.PasswordTooLong;
    const io = std.Io.Threaded.global_single_threaded.io();
    return crypto.pwhash.argon2.strHash(password, .{ .allocator = allocator, .params = password_params }, out, io) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidHash,
    };
}

/// Whether `password` matches a PHC Argon2 hash. A malformed hash, or one
/// with parameters far beyond the defaults, is an error.
pub fn verifyPassword(allocator: std.mem.Allocator, password: []const u8, hash: []const u8) PasswordError!bool {
    if (password.len > max_password_bytes) return error.PasswordTooLong;
    if (hash.len > max_password_hash_bytes or !std.mem.startsWith(u8, hash, "$argon2")) return error.InvalidHash;
    try checkPasswordCost(hash);
    const io = std.Io.Threaded.global_single_threaded.io();
    crypto.pwhash.argon2.strVerify(hash, password, .{ .allocator = allocator }, io) catch |err| return switch (err) {
        error.PasswordVerificationFailed => false,
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidHash,
    };
    return true;
}

/// A stored hash chooses its own cost: refuse ones that would let a
/// caller-supplied hash use unbounded memory or time.
fn checkPasswordCost(hash: []const u8) PasswordError!void {
    const params_start = std.mem.find(u8, hash, "$m=") orelse return error.InvalidHash;
    var fields = std.mem.tokenizeAny(u8, hash[params_start + 1 ..], ",$");
    while (fields.next()) |item| {
        if (item.len < 3 or item[1] != '=') break;
        const value = std.fmt.parseInt(u32, item[2..], 10) catch return error.InvalidHash;
        switch (item[0]) {
            'm' => if (value > 256 * 1024) return error.InvalidHash,
            't' => if (value > 16) return error.InvalidHash,
            'p' => if (value > 4) return error.InvalidHash,
            else => break,
        }
    }
}

// --- signatures ------------------------------------------------------------------

pub const Algorithm = enum {
    RS256,
    RS384,
    RS512,
    PS256,
    PS384,
    PS512,
    ES256,
    ES384,
    EdDSA,

    pub fn parse(name: []const u8) ?Algorithm {
        return std.meta.stringToEnum(Algorithm, name);
    }
};

pub const KeyError = error{ OutOfMemory, InvalidKey, UnsupportedKey, InvalidSignature };

const Jwk = struct {
    kty: []const u8,
    crv: ?[]const u8 = null,
    n: ?[]const u8 = null,
    e: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    d: ?[]const u8 = null,
};

fn parseJwk(arena: std.mem.Allocator, json: []const u8) KeyError!Jwk {
    return std.json.parseFromSliceLeaky(Jwk, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidKey,
    };
}

/// Base64url without padding (padding is tolerated), as JWK and JWS use.
fn decodeBase64Url(arena: std.mem.Allocator, text: []const u8) KeyError![]u8 {
    const trimmed = std.mem.trimEnd(u8, text, "=");
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(trimmed) catch return error.InvalidKey;
    const out = try arena.alloc(u8, size);
    decoder.decode(out, trimmed) catch return error.InvalidKey;
    return out;
}

fn field(arena: std.mem.Allocator, value: ?[]const u8) KeyError![]u8 {
    return decodeBase64Url(arena, value orelse return error.InvalidKey);
}

fn exactly(comptime n: usize, bytes: []const u8) KeyError![n]u8 {
    if (bytes.len != n) return error.InvalidKey;
    return bytes[0..n].*;
}

/// Whether `signature` is valid for `data` under the public key `jwk_json`
/// with `algorithm`. An unusable key is an error; a wrong signature is false.
pub fn verify(allocator: std.mem.Allocator, algorithm: Algorithm, jwk_json: []const u8, data: []const u8, signature: []const u8) KeyError!bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const jwk = try parseJwk(arena, jwk_json);
    switch (algorithm) {
        .RS256, .RS384, .RS512, .PS256, .PS384, .PS512 => {
            if (!std.mem.eql(u8, jwk.kty, "RSA")) return error.InvalidKey;
            var modulus: []const u8 = try field(arena, jwk.n);
            while (modulus.len > 0 and modulus[0] == 0) modulus = modulus[1..];
            const exponent = try field(arena, jwk.e);
            return verifyRsa(algorithm, modulus, exponent, data, signature);
        },
        .ES256 => return verifyEcdsa(crypto.sign.ecdsa.EcdsaP256Sha256, "P-256", arena, jwk, data, signature),
        .ES384 => return verifyEcdsa(crypto.sign.ecdsa.EcdsaP384Sha384, "P-384", arena, jwk, data, signature),
        .EdDSA => {
            const Ed25519 = crypto.sign.Ed25519;
            if (!std.mem.eql(u8, jwk.kty, "OKP") or !std.mem.eql(u8, jwk.crv orelse "", "Ed25519")) return error.InvalidKey;
            const public_key = Ed25519.PublicKey.fromBytes(try exactly(32, try field(arena, jwk.x))) catch return error.InvalidKey;
            if (signature.len != Ed25519.Signature.encoded_length) return false;
            Ed25519.Signature.fromBytes(signature[0..64].*).verify(data, public_key) catch return false;
            return true;
        },
    }
}

fn verifyRsa(algorithm: Algorithm, modulus: []const u8, exponent: []const u8, data: []const u8, signature: []const u8) KeyError!bool {
    const rsa = crypto.Certificate.rsa;
    if (signature.len != modulus.len) return false;
    switch (modulus.len) {
        inline 128, 256, 384, 512 => |length| {
            const public_key = rsa.PublicKey.fromBytes(exponent, modulus) catch return error.InvalidKey;
            const sig = signature[0..length];
            const result = switch (algorithm) {
                .RS256 => rsa.PKCS1v1_5Signature.verify(length, sig, data, public_key, crypto.hash.sha2.Sha256),
                .RS384 => rsa.PKCS1v1_5Signature.verify(length, sig, data, public_key, crypto.hash.sha2.Sha384),
                .RS512 => rsa.PKCS1v1_5Signature.verify(length, sig, data, public_key, crypto.hash.sha2.Sha512),
                .PS256 => rsa.PSSSignature.verify(length, sig, data, public_key, crypto.hash.sha2.Sha256),
                .PS384 => rsa.PSSSignature.verify(length, sig, data, public_key, crypto.hash.sha2.Sha384),
                .PS512 => rsa.PSSSignature.verify(length, sig, data, public_key, crypto.hash.sha2.Sha512),
                else => unreachable,
            };
            result catch return false;
            return true;
        },
        else => return error.UnsupportedKey,
    }
}

fn verifyEcdsa(comptime Scheme: type, curve: []const u8, arena: std.mem.Allocator, jwk: Jwk, data: []const u8, signature: []const u8) KeyError!bool {
    if (!std.mem.eql(u8, jwk.kty, "EC") or !std.mem.eql(u8, jwk.crv orelse "", curve)) return error.InvalidKey;
    const length = Scheme.Curve.Fe.encoded_length;
    const x = try exactly(length, try field(arena, jwk.x));
    const y = try exactly(length, try field(arena, jwk.y));
    const sec1 = [_]u8{4} ++ x ++ y;
    const public_key = Scheme.PublicKey.fromSec1(&sec1) catch return error.InvalidKey;
    // JWS signatures are r || s, not DER.
    if (signature.len != Scheme.Signature.encoded_length) return false;
    Scheme.Signature.fromBytes(signature[0..Scheme.Signature.encoded_length].*).verify(data, public_key) catch return false;
    return true;
}

pub const max_signature_length = 132;

/// Sign `data` with the private key `jwk_json` (which has `d`). ECDSA uses
/// `noise` for hedged signatures. RSA signing is not supported.
pub fn sign(allocator: std.mem.Allocator, algorithm: Algorithm, jwk_json: []const u8, data: []const u8, noise: [64]u8, out: *[max_signature_length]u8) KeyError![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const jwk = try parseJwk(arena, jwk_json);
    switch (algorithm) {
        .ES256 => return signEcdsa(crypto.sign.ecdsa.EcdsaP256Sha256, "P-256", arena, jwk, data, noise, out),
        .ES384 => return signEcdsa(crypto.sign.ecdsa.EcdsaP384Sha384, "P-384", arena, jwk, data, noise, out),
        .EdDSA => {
            const Ed25519 = crypto.sign.Ed25519;
            if (!std.mem.eql(u8, jwk.kty, "OKP") or !std.mem.eql(u8, jwk.crv orelse "", "Ed25519")) return error.InvalidKey;
            const pair = Ed25519.KeyPair.generateDeterministic(try exactly(32, try field(arena, jwk.d))) catch return error.InvalidKey;
            const signature = pair.sign(data, noise[0..Ed25519.noise_length].*) catch return error.InvalidKey;
            out[0..64].* = signature.toBytes();
            return out[0..64];
        },
        else => return error.UnsupportedKey,
    }
}

fn signEcdsa(comptime Scheme: type, curve: []const u8, arena: std.mem.Allocator, jwk: Jwk, data: []const u8, noise: [64]u8, out: *[max_signature_length]u8) KeyError![]u8 {
    if (!std.mem.eql(u8, jwk.kty, "EC") or !std.mem.eql(u8, jwk.crv orelse "", curve)) return error.InvalidKey;
    const secret = Scheme.SecretKey.fromBytes(try exactly(Scheme.SecretKey.encoded_length, try field(arena, jwk.d))) catch return error.InvalidKey;
    const pair = Scheme.KeyPair.fromSecretKey(secret) catch return error.InvalidKey;
    const signature = pair.sign(data, noise[0..Scheme.noise_length].*) catch return error.InvalidKey;
    const bytes = signature.toBytes();
    @memcpy(out[0..bytes.len], &bytes);
    return out[0..bytes.len];
}

// --- tests -------------------------------------------------------------------------

const testing = std.testing;

test "digests and HMAC match known vectors" {
    var out: [max_digest_length]u8 = undefined;
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &std.fmt.bytesToHex(digest(.sha256, "abc", &out)[0..32].*, .lower));
    try testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", &std.fmt.bytesToHex(digest(.sha1, "abc", &out)[0..20].*, .lower));
    // RFC 4231 test case 2.
    try testing.expectEqualStrings("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", &std.fmt.bytesToHex(hmac(.sha256, "Jefe", "what do ya want for nothing?", &out)[0..32].*, .lower));
    try testing.expect(timingSafeEqual("abc", "abc"));
    try testing.expect(!timingSafeEqual("abc", "abd"));
    try testing.expect(!timingSafeEqual("abc", "ab"));
}

test "passwords hash with Argon2id and verify" {
    var out: [max_password_hash_bytes]u8 = undefined;
    const hash = try hashPassword(testing.allocator, "correct horse", &out);
    try testing.expect(std.mem.startsWith(u8, hash, "$argon2id$v=19$m=19456,t=2,p=1$"));
    try testing.expect(try verifyPassword(testing.allocator, "correct horse", hash));
    try testing.expect(!try verifyPassword(testing.allocator, "wrong", hash));
    try testing.expectError(error.InvalidHash, verifyPassword(testing.allocator, "x", "not a hash"));
    try testing.expectError(error.InvalidHash, verifyPassword(testing.allocator, "x", "$argon2id$v=19$m=4194304,t=2,p=1$c2FsdHNhbHQ$aGFzaGhhc2g"));
}

test "ES256 and EdDSA sign and verify with JWKs" {
    var noise: [64]u8 = undefined;
    @memset(&noise, 7);
    var out: [max_signature_length]u8 = undefined;

    // A test key generated with `openssl ecparam -name prime256v1 -genkey`.
    const es_private =
        \\{"kty":"EC","crv":"P-256","x":"dVVMi-8em8Ge11fQg522KSESod7pB0S-Co7O182wgxs","y":"HJmEC_rhoHYeqzgdLUVgxptzUOVyWUgZlEw-cV69uOA","d":"PWh_rHcIn2l13uvK6EPTdFHk-EtlBRvy_uePs5EIxxk"}
    ;
    const es_public =
        \\{"kty":"EC","crv":"P-256","x":"dVVMi-8em8Ge11fQg522KSESod7pB0S-Co7O182wgxs","y":"HJmEC_rhoHYeqzgdLUVgxptzUOVyWUgZlEw-cV69uOA"}
    ;
    const es_signature = try sign(testing.allocator, .ES256, es_private, "payload", noise, &out);
    try testing.expectEqual(@as(usize, 64), es_signature.len);
    try testing.expect(try verify(testing.allocator, .ES256, es_public, "payload", es_signature));
    try testing.expect(!try verify(testing.allocator, .ES256, es_public, "tampered", es_signature));

    // RFC 8037 appendix A.1 key.
    const ed_private =
        \\{"kty":"OKP","crv":"Ed25519","d":"nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A","x":"11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"}
    ;
    const ed_signature = try sign(testing.allocator, .EdDSA, ed_private, "Example of Ed25519 signing", noise, &out);
    // RFC 8037 A.4: the signature over the JWS signing input is deterministic;
    // here, check that it verifies and that a wrong key fails.
    try testing.expect(try verify(testing.allocator, .EdDSA, ed_private, "Example of Ed25519 signing", ed_signature));
    try testing.expect(!try verify(testing.allocator, .EdDSA, ed_private, "other", ed_signature));
    try testing.expectError(error.InvalidKey, verify(testing.allocator, .EdDSA, es_public, "x", ed_signature));
    try testing.expectError(error.UnsupportedKey, sign(testing.allocator, .RS256, es_private, "x", noise, &out));
}

test "RS256 verifies the RFC 7515 appendix A.2 example" {
    const jwk =
        \\{"kty":"RSA","n":"ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ","e":"AQAB"}
    ;
    const signing_input = "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ";
    const signature_b64 = "cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrBp0igcN_IoypGlUPQGe77Rw";
    const signature = try std.testing.allocator.alloc(u8, try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(signature_b64));
    defer std.testing.allocator.free(signature);
    try std.base64.url_safe_no_pad.Decoder.decode(signature, signature_b64);
    try testing.expect(try verify(testing.allocator, .RS256, jwk, signing_input, signature));
    try testing.expect(!try verify(testing.allocator, .RS256, jwk, signing_input ++ "x", signature));
    try testing.expect(!try verify(testing.allocator, .RS256, jwk, signing_input, signature[1..]));
    try testing.expectError(error.InvalidKey, verify(testing.allocator, .RS256, "{\"kty\":\"EC\"}", signing_input, signature));
}
