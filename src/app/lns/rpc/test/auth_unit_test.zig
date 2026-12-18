//! Port of `test/lns_rpc/auth_unit_test.ml`: the pure parts of API-key
//! authentication. Deterministic: fixed seeds, explicit monotonic times.
//! Sections whose modules are not ported yet (the verification cache,
//! argument validation) land with them.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const rpc = @import("../../rpc.zig");
const SecretHash = rpc.SecretHash;
const ApiKey = rpc.ApiKey;
const Timestamp = rpc.Timestamp;
const AuthLimit = rpc.AuthLimit;
const ResourceId = @import("../../domain.zig").ResourceId;

var failures: usize = 0;

fn check(label: []const u8, passed: bool) void {
    if (!passed) {
        failures += 1;
        std.debug.print("FAIL: {s}\n", .{label});
    }
}

fn finish() !void {
    defer failures = 0;
    if (failures > 0) return error.TestFailures;
}

const Random = struct {
    prng: std.Random.DefaultPrng,

    pub fn bytes(self: *Random, arena: Allocator, n: usize) Allocator.Error![]const u8 {
        const out = try arena.alloc(u8, n);
        self.prng.random().bytes(out);
        return out;
    }
};

// PBKDF2-HMAC-SHA-256 test vectors (RFC 7914 §11 and the widely published
// SHA-256 counterparts of RFC 6070).
test "lns_rpc auth: pbkdf2 vectors" {
    const Case = struct { []const u8, []const u8, i64, []const u8 };
    for ([_]Case{
        .{ "password", "salt", 1, "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b" },
        .{ "password", "salt", 2, "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43" },
        .{ "password", "salt", 4096, "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a" },
    }) |case| {
        const actual = std.fmt.bytesToHex(try SecretHash.derive(case[2], case[1], case[0]), .lower);
        check("pbkdf2 vector", std.mem.eql(u8, &actual, case[3]));
    }
    check("derive rejects 0 iterations", SecretHash.derive(0, "s", "p") == error.InvalidArgument);
    try finish();
}

test "lns_rpc auth: verifier format" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    check("Pigeon defaults", SecretHash.default_iterations == 600_000 and SecretHash.salt_bytes == 16);
    var salt: [16]u8 = undefined;
    for (&salt, 0..) |*b, i| b.* = @intCast(i);
    const digest = try SecretHash.derive(3, &salt, "tgl_k_secret");
    const verifier = try SecretHash.Verifier.make(.api_key, 3, &salt, &digest);
    const text = try verifier.encode(arena);
    var digest_b64: [44]u8 = undefined;
    const digest_text = std.base64.standard.Encoder.encode(&digest_b64, &digest);
    const expected = try std.mem.concat(arena, u8, &.{ "pgl-api-key-pbkdf2-sha256$v=1$i=3$AAECAwQFBgcICQoLDA0ODw==$", digest_text });
    check("api key verifier text", std.mem.eql(u8, text, expected));
    if (SecretHash.parse(.api_key, text)) |parsed| {
        check("parsed iterations", parsed.iterations == 3);
        check("parsed salt", std.mem.eql(u8, &parsed.salt, &salt));
        check("matches the right secret", parsed.matches(&try SecretHash.derive(3, &salt, "tgl_k_secret")));
        check("does not match another secret", !parsed.matches(&try SecretHash.derive(3, &salt, "tgl_k_other")));
    } else check("parse own encoding", false);
    check("password scheme is distinct", SecretHash.parse(.password, text) == null);
    const prefix = "pgl-api-key-pbkdf2-sha256$v=1$";
    for ([_][]const u8{
        "",
        "pgl-api-key-pbkdf2-sha256$v=2$i=3$AAECAwQFBgcICQoLDA0ODw==$x",
        try std.mem.concat(arena, u8, &.{ prefix, "i=03$AAECAwQFBgcICQoLDA0ODw==$", digest_text }),
        try std.mem.concat(arena, u8, &.{ prefix, "i=0$AAECAwQFBgcICQoLDA0ODw==$", digest_text }),
        try std.mem.concat(arena, u8, &.{ prefix, "i=99999999$AAECAwQFBgcICQoLDA0ODw==$", digest_text }),
        try std.mem.concat(arena, u8, &.{ prefix, "i=3$AAECAw==$", digest_text }),
        prefix ++ "i=3$AAECAwQFBgcICQoLDA0ODw==$AAAA",
        try std.mem.concat(arena, u8, &.{ text, "$" }),
    }) |bad| check("verifier rejected", SecretHash.parse(.api_key, bad) == null);
    try finish();
}

test "lns_rpc auth: token format" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: Random = .{ .prng = .init(20261120) };
    for (0..200) |_| {
        const raw = try random.bytes(arena, 8);
        const hex = std.fmt.bytesToHex(raw[0..8].*, .lower);
        const key_id = try ResourceId.ofString(&hex);
        const token = try ApiKey.generate(arena, &random, key_id);
        const text = token.token;
        check("token prefix", std.mem.startsWith(u8, text, try std.mem.concat(arena, u8, &.{ try ApiKey.keyPrefix(arena, key_id), "_" })));
        check("token length", text.len == 4 + 16 + 1 + 64);
        if (ApiKey.parse(text)) |parsed| {
            check("round trip id", parsed.id.eql(key_id));
            check("round trip token", std.mem.eql(u8, parsed.token, text));
        } else check("parse generated token", false);
    }
    const secret = &@as([64]u8, @splat('a'));
    const a63 = &@as([63]u8, @splat('a'));
    const a65 = &@as([65]u8, @splat('a'));
    const upper = &@as([64]u8, @splat('A'));
    for ([_][]const u8{ "tgl_a_" ++ secret, "tgl_key-1_" ++ secret }) |good| check("accept", ApiKey.parse(good) != null);
    for ([_][]const u8{
        "",
        "tgl__" ++ secret,
        "pgl_a_" ++ secret,
        "tgl_a_" ++ a63,
        "tgl_a_" ++ a65,
        "tgl_a_" ++ upper,
        "tgl_A_" ++ secret,
        "tgl_a-_" ++ secret ++ "x",
        "tgl_a_b_" ++ secret,
        "tgl_-a_" ++ secret,
        "tgl_" ++ secret ++ "_" ++ secret,
        "tgl_admin_secret",
    }) |bad| check("reject", ApiKey.parse(bad) == null);
    // Random garbage never fails.
    for (0..500) |_| {
        const n = random.prng.random().uintLessThan(usize, 160);
        _ = ApiKey.parse(try random.bytes(arena, n));
    }
    const fp = std.fmt.bytesToHex(ApiKey.fingerprint("abc"), .lower);
    check("fingerprint is SHA-256", std.mem.eql(u8, &fp, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    try finish();
}

test "lns_rpc auth: timestamps" {
    var buf: [23]u8 = undefined;
    const Case = struct { i64, []const u8 };
    for ([_]Case{
        .{ 0, "1970-01-01 00:00:00.000" },
        .{ 1_700_000_000_123, "2023-11-14 22:13:20.123" },
        .{ 951_782_400_000, "2000-02-29 00:00:00.000" },
        .{ Timestamp.max_ms, "9999-12-31 23:59:59.999" },
    }) |case| {
        check("to_sql", std.mem.eql(u8, try Timestamp.toSql(case[0], &buf), case[1]));
        check("of_sql", Timestamp.ofSql(case[1]) == case[0]);
    }
    check("CURRENT_TIMESTAMP form", Timestamp.ofSql("2023-11-14 22:13:20") == 1_700_000_000_000);
    for ([_][]const u8{
        "",
        "2023-02-29 00:00:00",
        "2023-13-01 00:00:00",
        "2023-11-14T22:13:20",
        "2023-11-14 24:00:00",
        "1969-12-31 23:59:59",
        "2023-11-14 22:13:20.12",
    }) |bad| check("reject", Timestamp.ofSql(bad) == null);
    check("to_sql rejects out of range", Timestamp.toSql(-1, &buf) == error.InvalidArgument and Timestamp.toSql(Timestamp.max_ms + 1, &buf) == error.InvalidArgument);
    var prng: std.Random.DefaultPrng = .init(7);
    for (0..1000) |_| {
        const ms = prng.random().intRangeLessThan(i64, 0, Timestamp.max_ms);
        check("round trip", Timestamp.ofSql(try Timestamp.toSql(ms, &buf)) == ms);
    }
    try finish();
}

fn at(seconds: f64) u64 {
    return @intFromFloat(seconds * 1e9);
}

test "lns_rpc auth: failure limiter" {
    var limit = try AuthLimit.Limiter.init(.{ .max_failures = 3, .window = 30 });
    check("fresh connection admitted", limit.admit(at(0)) == null);
    limit.recordFailure(at(1));
    limit.recordFailure(at(2));
    check("two failures admitted", limit.admit(at(2)) == null);
    limit.recordFailure(at(3));
    check("retry after 20 s", limit.admit(at(11)) == 20_000);
    check("blocked until the window ends", limit.admit(at(30.9)) != null);
    check("admitted after the window", limit.admit(at(31)) == null);
    limit.recordFailure(at(31));
    check("new window counts from one", limit.admit(at(31)) == null);
    check("invalid config", AuthLimit.Limiter.init(.{ .max_failures = 0, .window = 1 }) == error.InvalidArgument);
    check("invalid window", AuthLimit.Limiter.init(.{ .max_failures = 1, .window = std.math.inf(f64) }) == error.InvalidArgument);
    try finish();
}

// PORT STATUS
// source: test/lns_rpc/auth_unit_test.ml
// todos: cache (key_cache) and validation (validate) sections; the
//        `with_connection`/`current` checks move to the server port
// confidence: medium
