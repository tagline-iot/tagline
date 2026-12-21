//! Station bearer credential file parser and verifier.
//! Port of `bin/lns/station_credentials.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Domain = @import("domain.zig");
const unix = @import("lorawan_cli/unix.zig");
const Result = @import("../../lib/result.zig").Result;

pub const max_entries = 4096;
pub const max_bytes = max_entries * 82;

pub const Credentials = struct {
    entries: std.AutoHashMapUnmanaged(u64, [64]u8) = .empty,
    verifiers: std.AutoHashMapUnmanaged([64]u8, void) = .empty,

    pub fn deinit(self: *Credentials, gpa: Allocator) void {
        self.entries.deinit(gpa);
        self.verifiers.deinit(gpa);
        self.* = undefined;
    }

    pub fn authenticate(self: *const Credentials, bearer: []const u8) ?u64 {
        if (bearer.len != 64) return null;
        for (bearer) |ch| if (!isHex(ch)) return null;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bearer, &digest, .{});
        const verifier = std.fmt.bytesToHex(digest, .lower);
        var matched: ?u64 = null;
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            const gateway = entry.key_ptr.*;
            const expected = entry.value_ptr.*;
            if (std.crypto.timing_safe.eql([64]u8, verifier, expected)) matched = gateway;
        }
        return matched;
    }
};

fn isHex(ch: u8) bool {
    return switch (ch) {
        '0'...'9', 'a'...'f', 'A'...'F' => true,
        else => false,
    };
}

fn parseRow(gpa: Allocator, credentials: *Credentials, line: usize, row: []const u8) (Allocator.Error || error{InvalidRow})!void {
    const split = std.mem.indexOfScalar(u8, row, ' ') orelse return error.InvalidRow;
    if (split == 0 or split + 1 >= row.len or std.mem.indexOfScalar(u8, row[split + 1 ..], ' ') != null) return error.InvalidRow;
    const gateway = Domain.Eui64.ofString(row[0..split]) catch return error.InvalidRow;
    if (gateway.bits == 0) return error.InvalidRow;
    const text = row[split + 1 ..];
    if (text.len != 64) return error.InvalidRow;
    var verifier: [64]u8 = undefined;
    for (text, 0..) |ch, i| {
        if (!isHex(ch)) return error.InvalidRow;
        verifier[i] = std.ascii.toLower(ch);
    }
    if (credentials.entries.contains(gateway.bits)) return error.InvalidRow;
    if (credentials.verifiers.contains(verifier)) return error.InvalidRow;
    try credentials.entries.put(gpa, gateway.bits, verifier);
    errdefer _ = credentials.entries.remove(gateway.bits);
    try credentials.verifiers.put(gpa, verifier, {});
    _ = line;
}

/// Parse lines of `gateway-eui sha256-verifier`; a final newline is allowed.
pub fn parse(gpa: Allocator, contents: []const u8) (Allocator.Error || error{MalformedCredentials})!Credentials {
    var credentials: Credentials = .{};
    errdefer credentials.deinit(gpa);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    const line_count = std.mem.count(u8, contents, "\n") + 1;
    var line: usize = 1;
    while (lines.next()) |row| : (line += 1) {
        if (row.len == 0) {
            if (line == line_count) continue;
            return error.MalformedCredentials;
        }
        if (line > max_entries) return error.MalformedCredentials;
        parseRow(gpa, &credentials, line, row) catch return error.MalformedCredentials;
    }
    if (credentials.entries.count() == 0) return error.MalformedCredentials;
    return credentials;
}

/// Read a bounded regular file; private files must belong to this uid and
/// grant no group or other permissions.
pub fn readFile(gpa: Allocator, path: []const u8, private_file: bool, max_size: usize) Allocator.Error!Result([]u8, []const u8) {
    const zpath = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(zpath);
    const fd = std.c.open(zpath, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true });
    if (fd < 0) return .{ .err = "cannot read file" };
    defer _ = std.c.close(fd);
    const stat = unix.fstat(fd) orelse return .{ .err = "cannot read file" };
    if (stat.mode & 0o170000 != 0o100000) return .{ .err = "expected a regular file" };
    if (private_file and (stat.uid != std.c.geteuid() or stat.mode & 0o077 != 0)) return .{ .err = "must be owned by the effective user and private (mode 0600 or stricter)" };
    if (stat.size > max_size) return .{ .err = "file is too large" };
    const bytes = try gpa.alloc(u8, max_size + 1);
    var transferred = false;
    defer if (!transferred) gpa.free(bytes);
    var len: usize = 0;
    while (len <= max_size) {
        const n = std.c.read(fd, bytes[len..].ptr, max_size + 1 - len);
        if (n < 0) return .{ .err = "cannot read file" };
        if (n == 0) break;
        len += @intCast(n);
    }
    if (len > max_size) return .{ .err = "file is too large" };
    const contents = try gpa.realloc(bytes, len);
    transferred = true;
    return .{ .ok = contents };
}

pub fn load(gpa: Allocator, path: []const u8) (Allocator.Error || error{MalformedCredentials})!Credentials {
    const contents = switch (try readFile(gpa, path, true, max_bytes)) {
        .ok => |value| value,
        .err => return error.MalformedCredentials,
    };
    defer gpa.free(contents);
    return parse(gpa, contents);
}

// PORT STATUS
// source: bin/lns/station_credentials.ml
// status: parser, private-file checks and constant-time bearer verification ported.
