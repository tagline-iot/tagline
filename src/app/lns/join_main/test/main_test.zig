//! Command-line parsing of `tagline-lns-join` (Cmdliner's behaviour in
//! `bin/lns_join/main.ml`).

const std = @import("std");
const main = @import("../main.zig");

fn parsed(args: []const []const u8) !main.Options {
    return switch (main.parse(args)) {
        .ok => |o| o,
        .err => error.ParseFailed,
    };
}

test "lns_join main: options" {
    const o = try parsed(&.{ "--socket", "/run/j/s", "--db=/var/j.db", "-vv", "--verbose", "--stop-on-stdin-eof" });
    try std.testing.expectEqualStrings("/run/j/s", o.socket);
    try std.testing.expectEqualStrings("/var/j.db", o.db);
    try std.testing.expectEqual(@as(usize, 3), o.verbosity);
    try std.testing.expect(o.stop_on_stdin_eof);
    const defaults = try parsed(&.{ "--db", "d", "--socket=s" });
    try std.testing.expectEqual(@as(usize, 0), defaults.verbosity);
    try std.testing.expect(!defaults.stop_on_stdin_eof);
}

test "lns_join main: command-line errors" {
    try std.testing.expect(main.parse(&.{ "--socket", "s" }).err == .missing);
    try std.testing.expect(main.parse(&.{ "--socket", "s", "--db" }).err == .needs_value);
    try std.testing.expect(main.parse(&.{ "--socket", "s", "--db", "d", "--port" }).err == .unknown);
    try std.testing.expect(main.parse(&.{ "--socket", "s", "--db", "d", "-x" }).err == .unknown);
}

// PORT STATUS
// source: bin/lns_join/main.ml (Cmdliner term)
// todos: 0    confidence: high
