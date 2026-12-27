//! OCaml `('a, 'e) result` for errors that carry data.
//!
//! Zig error sets cannot carry payloads, so a ported OCaml function whose
//! `Error` constructor holds data that callers, RPC replies or tests read
//! returns `Result(T, E)` with `E` a `union(enum)` mirroring the OCaml
//! variant (docs/lns-port/PORTING.md §7). Plain tags use Zig error unions.

/// `Ok of T | Error of E`.
pub fn Result(comptime T: type, comptime E: type) type {
    return union(enum) {
        ok: T,
        err: E,

        const Self = @This();

        pub fn isOk(self: Self) bool {
            return self == .ok;
        }

        /// `Result.map`.
        pub fn map(self: Self, comptime U: type, f: fn (T) U) Result(U, E) {
            return switch (self) {
                .ok => |v| .{ .ok = f(v) },
                .err => |e| .{ .err = e },
            };
        }
    };
}

test "Result holds either an ok value or an error payload" {
    const std = @import("std");
    const E = union(enum) { too_long: struct { length: usize } };
    const R = Result(u8, E);
    const good: R = .{ .ok = 3 };
    const bad: R = .{ .err = .{ .too_long = .{ .length = 9 } } };
    try std.testing.expect(good.isOk());
    try std.testing.expectEqual(@as(usize, 9), bad.err.too_long.length);
    const doubled = good.map(u16, struct {
        fn f(v: u8) u16 {
            return @as(u16, v) * 2;
        }
    }.f);
    try std.testing.expectEqual(@as(u16, 6), doubled.ok);
}
