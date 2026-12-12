//! Process isolation for function invocations (ADR-0007).
//!
//! A binary that hosts sandboxes calls `main` first thing with its argv:
//!
//!     if (functions.sandbox.main(argv)) |status| return status;
//!
//! A worker owns a `Supervisor`, which runs invocations in a confined
//! child process of that same binary.

const std = @import("std");
pub const protocol = @import("sandbox/protocol.zig");
pub const confine = @import("sandbox/confine.zig");
pub const child = @import("sandbox/child.zig");
pub const supervisor = @import("sandbox/supervisor.zig");

pub const Supervisor = supervisor.Supervisor;
pub const Config = supervisor.Config;
pub const NamespacePolicy = confine.NamespacePolicy;
pub const marker = supervisor.marker;
pub const selftest = supervisor.selftest;

/// Run the sandbox role this process was started for, or return null when
/// it was started normally. The returned value is the exit status.
pub fn main(args: []const [*:0]const u8) ?u8 {
    if (args.len < 2) return null;
    const role = std.mem.span(args[1]);
    if (std.mem.eql(u8, role, supervisor.marker)) return child.main(args);
    if (std.mem.eql(u8, role, supervisor.selftest_marker)) return child.selftest(args);
    return null;
}

test {
    _ = protocol;
    _ = confine;
    _ = child;
    _ = supervisor;
    _ = @import("sandbox/sandbox_test.zig");
}
