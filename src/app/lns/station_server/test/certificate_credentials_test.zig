//! Port of test/basic_station_server/certificate_credentials_test.ml.

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const Server = @import("../../station_server.zig");
const Credentials = Server.CertificateCredentials;

fn row(value: []const u8, gateway: u64) Credentials.Row {
    return .{ .fingerprint_sha256 = value, .gateway = gateway };
}

test "certificate credentials" {
    const a: [64]u8 = @splat('a');
    const b: [64]u8 = @splat('b');
    var credentials = try Credentials.create(gpa, &.{row(&a, 1)});
    defer credentials.deinit(gpa);
    try testing.expectEqual(@as(?Server.Identity, .{ .client_certificate = 1 }), credentials.find(&a));
    try testing.expectEqual(@as(?Server.Identity, null), credentials.find(&b));
    try testing.expectError(error.DuplicateFingerprint, Credentials.create(gpa, &.{ row(&a, 1), row(&a, 2) }));
    try testing.expectError(error.MalformedFingerprint, Credentials.create(gpa, &.{row("not-a-fingerprint", 1)}));
    try testing.expectError(error.DuplicateGateway, Credentials.create(gpa, &.{ row(&a, 1), row(&b, 1) }));
    try testing.expectEqual(@as(?Server.Identity, null), credentials.authenticate(null));
}

test "certificate credentials fingerprint" {
    // SHA-256 of the DER bytes, lowercase hex (Digestif `to_hex`).
    try testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &Credentials.fingerprint(""));
    const der = "certificate";
    var credentials = try Credentials.create(gpa, &.{row(&Credentials.fingerprint(der), 7)});
    defer credentials.deinit(gpa);
    try testing.expectEqual(@as(?Server.Identity, .{ .client_certificate = 7 }), credentials.authenticate(der));
}
