//! Own the LNS-side JoinClient and, in development mode, its private join DB.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AsyncCore = @import("../../../lib/async/async_core.zig");
const Observability = @import("../../../lib/observability.zig");
const CliConfig = @import("../cli/config.zig");
const Join = @import("../join.zig");
const JoinClient = @import("../join_client.zig").Client;
const Db = @import("../../../lib/db/lns_storage.zig").Db;

pub const Runtime = struct {
    gpa: Allocator,
    clock: AsyncCore.Clock,
    observer: Observability.Observer,
    client: *JoinClient,
    db: ?Db = null,
    boot_id: [36]u8 = undefined,

    pub const InitError = Allocator.Error || error{
        InvalidArgument,
        JoinDatabaseUnavailable,
        BootIdUnavailable,
    };

    /// Create a socket client or the development-only in-process client.
    /// Keep this value stationary until every RPC and uplink join call ends.
    pub fn init(
        self: *Runtime,
        gpa: Allocator,
        loop: @import("../../../lib/uv.zig").Loop,
        clock: AsyncCore.Clock,
        config: CliConfig.Join,
        timeout_seconds: f64,
        observer: Observability.Observer,
    ) InitError!void {
        const timeout_ns_float = timeout_seconds * @as(f64, @floatFromInt(std.time.ns_per_s));
        if (!std.math.isFinite(timeout_ns_float) or timeout_ns_float < 1 or timeout_ns_float >= 5 * @as(f64, @floatFromInt(std.time.ns_per_s)))
            return error.InvalidArgument;
        const timeout_ns: u64 = @intFromFloat(timeout_ns_float);
        self.* = .{ .gpa = gpa, .clock = clock, .observer = observer, .client = undefined };
        switch (config) {
            .socket => |path| {
                self.client = JoinClient.unixSocket(gpa, loop, clock, timeout_ns, path) catch |err| return switch (err) {
                    error.InvalidArgument => error.InvalidArgument,
                    error.OutOfMemory => error.OutOfMemory,
                };
            },
            .in_process => |value| {
                const db = switch (Join.Commissioning.openDb(gpa, value.db)) {
                    .ok => |opened| opened,
                    .err => return error.JoinDatabaseUnavailable,
                };
                self.db = db;
                errdefer {
                    Join.Commissioning.close(&self.db.?);
                    self.db = null;
                }
                try readBootId(&self.boot_id);
                self.client = JoinClient.inProcessForDevelopment(
                    gpa,
                    clock,
                    timeout_ns,
                    observer,
                    &self.boot_id,
                    .{ .context = self, .now_ms = monotonicMs },
                    &self.db.?,
                ) catch |err| return switch (err) {
                    error.InvalidArgument => error.InvalidArgument,
                    error.OutOfMemory => error.OutOfMemory,
                };
            },
        }
    }

    pub fn deinit(self: *Runtime) void {
        self.client.destroy();
        if (self.db) |*db| Join.Commissioning.close(db);
        self.* = undefined;
    }

    fn monotonicMs(context: ?*const anyopaque) i64 {
        const self: *const Runtime = @ptrCast(@alignCast(context.?));
        return @intCast(self.clock.now() / std.time.ns_per_ms);
    }
};

fn readBootId(out: *[36]u8) Runtime.InitError!void {
    const fd = std.c.open("/proc/sys/kernel/random/boot_id", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.BootIdUnavailable;
    defer _ = std.c.close(fd);
    var buf: [64]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return error.BootIdUnavailable;
    const bytes = buf[0..@intCast(n)];
    const len = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    if (len != out.len) return error.BootIdUnavailable;
    @memcpy(out, bytes[0..len]);
}
