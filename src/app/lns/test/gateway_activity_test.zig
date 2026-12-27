//! Gateway activity is stored in batches, only for registered gateways, and
//! survives a batch that could not be written.

const std = @import("std");
const testing = std.testing;
const uv = @import("../../../lib/uv.zig");
const Session = @import("../../../lib/lorawan/gwmp/udp_session.zig");
const Gwmp = @import("../../../lib/lorawan/gwmp/gwmp.zig");
const Store = @import("../store.zig");
const Recorder = @import("../gateway_activity.zig").Recorder;
const flush_interval_ns = @import("../gateway_activity.zig").flush_interval_ns;
const support = @import("../store/test/support.zig");

const registered = "00112233445566aa";
const noon_ms: i64 = 1_798_286_400_000; // 2026-12-26 12:00:00 UTC

fn observed(eui: []const u8, kind: @FieldType(Session.Observed, "kind")) Session.Observed {
    return .{ .gateway = Gwmp.GatewayEui.ofHex(eui).?, .source = Session.Address.v("\x7f\x00\x00\x01", 40000).?, .kind = kind };
}

const Fixture = struct {
    tmp: support.TempPath = .{},
    storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    db: Store.T = undefined,
    service: *Store.Service.Service = undefined,
    recorder: Recorder = .{},

    fn init(self: *Fixture) !void {
        try self.tmp.init("gateway-activity");
        self.db = try support.openDb(self.tmp.path);
        try self.db.exec("INSERT INTO tenants (tenant_id,name) VALUES ('alpha','Alpha');" ++
            "INSERT INTO gateways (gateway_eui,tenant_id,name) VALUES ('" ++ registered ++ "','alpha','Gateway')");
        self.loop = try uv.Loop.init(&self.storage);
        self.service = try Store.Service.Service.start(testing.allocator, self.loop, .{ .path = self.tmp.path, .deadline_capacity = 4, .normal_capacity = 4, .read_capacity = 4, .reader_count = 1 });
        try self.recorder.init(testing.allocator, self.service);
    }

    fn deinit(self: *Fixture) void {
        self.service.destroy();
        self.recorder.deinit();
        self.loop.run(.default) catch {};
        self.loop.close() catch {};
        self.db.close();
        self.tmp.deinit();
    }

    fn settle(self: *Fixture) !void {
        for (0..5000) |_| {
            self.loop.run(.nowait) catch {};
            if (!self.recorder.pending) return;
            const ms: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
            _ = std.c.nanosleep(&ms, null);
        }
        return error.Timeout;
    }

    fn expectRow(self: *Fixture, expected: []const u8) !void {
        var rows = try self.db.query("SELECT group_concat(concat_ws('|', gateway_eui, tenant_id, remote_endpoint, last_seen_at, " ++
            "coalesce(last_pull_at,'-'), coalesce(last_tx_ack_at,'-'), coalesce(gps_locked,'-'), packets_received, packets_transmitted, tx_failures)) FROM gateway_status", &.{});
        defer rows.deinit();
        try testing.expect(try rows.next());
        try testing.expectEqualStrings(expected, rows.columnText(0));
    }
};

test "gateway activity is stored for registered gateways" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const id = Gwmp.GatewayEui.ofHex(registered).?.toU64();

    f.recorder.seen(observed(registered, .pull_data), noon_ms);
    f.recorder.seen(observed("00000000000000ff", .pull_data), noon_ms);
    f.recorder.poll(1);
    try f.settle();
    try f.expectRow(registered ++ "|alpha|udp://127.0.0.1:40000|2026-12-26 12:00:00.000|2026-12-26 12:00:00.000|-|-|0|0|0");

    // Within the interval nothing is written; afterwards counts accumulate
    // and times that did not change are kept.
    f.recorder.seen(observed(registered, .push_data), noon_ms + 1000);
    f.recorder.received(id, noon_ms + 1000);
    f.recorder.poll(2);
    try testing.expect(!f.recorder.pending);
    f.recorder.poll(1 + flush_interval_ns);
    try f.settle();
    f.recorder.seen(observed(registered, .tx_ack), noon_ms + 2000);
    f.recorder.received(id, noon_ms + 2000);
    f.recorder.transmitted(id, true, noon_ms + 2000);
    f.recorder.transmitted(id, false, noon_ms + 2000);
    f.recorder.flush();
    try f.settle();
    try f.expectRow(registered ++ "|alpha|udp://127.0.0.1:40000|2026-12-26 12:00:02.000|2026-12-26 12:00:00.000|2026-12-26 12:00:02.000|-|2|1|1");
}

test "gateway activity survives a failed write" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const id = Gwmp.GatewayEui.ofHex(registered).?.toU64();

    try f.db.exec("ALTER TABLE gateway_status RENAME TO hidden_status");
    f.recorder.seen(observed(registered, .pull_data), noon_ms);
    f.recorder.received(id, noon_ms);
    f.recorder.flush();
    // Counted after its packet's batch was taken: still a time it was seen.
    f.recorder.received(id, noon_ms + 500);
    try f.settle();
    try f.db.exec("ALTER TABLE hidden_status RENAME TO gateway_status");
    f.recorder.flush();
    try f.settle();
    try f.expectRow(registered ++ "|alpha|udp://127.0.0.1:40000|2026-12-26 12:00:00.500|2026-12-26 12:00:00.000|-|-|2|0|0");
}
