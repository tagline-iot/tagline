//! Collects what Semtech UDP gateways do and stores it in batches, so a
//! keepalive every few seconds does not cost a database write each.
//!
//! Every function runs on the loop thread; the write runs on the Store
//! worker. Counts from a batch that could not be written are kept for the
//! next one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("compat").Result;
const Session = @import("lorawan").udp_session;
const logger = @import("../../lib/logger.zig");
const Eui64 = @import("domain.zig").Eui64;
const Store = @import("store.zig");

const Activity = Store.GatewayStatus.Activity;

pub const flush_interval_ns = 10 * std.time.ns_per_s;
/// GWMP is unauthenticated: this bounds what spoofed EUIs can occupy
/// between two writes.
pub const max_gateways = 4096;

const Entry = struct {
    source: ?Session.Address = null,
    last_seen_ms: i64,
    last_pull_ms: ?i64 = null,
    last_tx_ack_ms: ?i64 = null,
    packets_received: i64 = 0,
    packets_transmitted: i64 = 0,
    tx_failures: i64 = 0,

    /// Add an older entry whose write failed.
    fn addOlder(self: *Entry, older: Entry) void {
        self.source = self.source orelse older.source;
        self.last_pull_ms = self.last_pull_ms orelse older.last_pull_ms;
        self.last_tx_ack_ms = self.last_tx_ack_ms orelse older.last_tx_ack_ms;
        self.packets_received += older.packets_received;
        self.packets_transmitted += older.packets_transmitted;
        self.tx_failures += older.tx_failures;
    }
};

const Map = std.AutoHashMapUnmanaged(u64, Entry);
const Operation = Store.Service.Op(*Recorder, void, void);

/// Initialize in place; the address must stay stable while `pending`.
pub const Recorder = struct {
    gpa: Allocator = undefined,
    service: *Store.Service.Service = undefined,
    current: Map = .empty,
    /// The batch being written; empty unless `pending`.
    writing: Map = .empty,
    op: Operation = undefined,
    next_flush_ns: i64 = 0,
    initialized: bool = false,
    pending: bool = false,

    pub fn init(self: *Recorder, gpa: Allocator, service: *Store.Service.Service) Allocator.Error!void {
        self.* = .{ .gpa = gpa, .service = service };
        errdefer self.current.deinit(gpa);
        try self.current.ensureTotalCapacity(gpa, max_gateways);
        try self.writing.ensureTotalCapacity(gpa, max_gateways);
        self.initialized = true;
    }

    pub fn deinit(self: *Recorder) void {
        if (!self.initialized) return;
        std.debug.assert(!self.pending);
        self.current.deinit(self.gpa);
        self.writing.deinit(self.gpa);
        self.initialized = false;
    }

    /// The gateway's entry in the current batch, with `now_ms` as a time it
    /// was seen: a batch may start between a packet and its contents.
    fn entry(self: *Recorder, gateway: u64, now_ms: i64) ?*Entry {
        if (!self.initialized) return null;
        if (self.current.getPtr(gateway)) |found| {
            found.last_seen_ms = @max(found.last_seen_ms, now_ms);
            return found;
        }
        if (self.current.count() >= max_gateways) return null;
        const added = self.current.getOrPutAssumeCapacity(gateway);
        added.value_ptr.* = .{ .last_seen_ms = now_ms };
        return added.value_ptr;
    }

    /// A datagram arrived from the gateway.
    pub fn seen(self: *Recorder, observed: Session.Observed, now_ms: i64) void {
        const e = self.entry(observed.gateway.toU64(), now_ms) orelse return;
        e.source = observed.source;
        switch (observed.kind) {
            .push_data => {},
            .pull_data => e.last_pull_ms = now_ms,
            .tx_ack => e.last_tx_ack_ms = now_ms,
        }
    }

    /// An uplink packet from a datagram already reported to `seen`.
    pub fn received(self: *Recorder, gateway: u64, now_ms: i64) void {
        if (self.entry(gateway, now_ms)) |e| e.packets_received += 1;
    }

    /// The gateway's answer to a downlink. Downlinks it never answers are
    /// not counted.
    pub fn transmitted(self: *Recorder, gateway: u64, accepted: bool, now_ms: i64) void {
        const e = self.entry(gateway, now_ms) orelse return;
        if (accepted) e.packets_transmitted += 1 else e.tx_failures += 1;
    }

    pub fn poll(self: *Recorder, now_ns: i64) void {
        if (now_ns < self.next_flush_ns) return;
        self.next_flush_ns = now_ns +| flush_interval_ns;
        self.flush();
    }

    /// Queue what was collected, unless a write is still running.
    pub fn flush(self: *Recorder) void {
        if (!self.initialized or self.pending or self.current.count() == 0) return;
        std.mem.swap(Map, &self.current, &self.writing);
        self.op = .{ .context = self, .operation = write, .done = done };
        self.pending = true;
        if (self.op.write(self.service, .normal) != null) self.finish(false);
    }

    fn write(self: *Recorder, db: *Store.T) anyerror!Result(void, void) {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const batch = try arena.alloc(Activity, self.writing.count());
        var it = self.writing.iterator();
        for (batch) |*activity| {
            const item = it.next().?;
            const e = item.value_ptr.*;
            activity.* = .{
                .gateway = .{ .bits = item.key_ptr.* },
                .remote_endpoint = if (e.source) |source| try std.fmt.allocPrint(arena, "udp://{f}", .{source}) else null,
                .last_seen_ms = e.last_seen_ms,
                .last_pull_ms = e.last_pull_ms,
                .last_tx_ack_ms = e.last_tx_ack_ms,
                .packets_received = e.packets_received,
                .packets_transmitted = e.packets_transmitted,
                .tx_failures = e.tx_failures,
            };
        }
        try Store.GatewayStatus.record(db, arena, batch);
        return .{ .ok = {} };
    }

    fn done(self: *Recorder, outcome: Operation.Outcome) void {
        const stored = if (outcome) |result| result == .ok else |_| false;
        if (!stored) logger.warn("lns.gateway", "status_write_failed", "gateway status could not be stored", .{});
        self.finish(stored);
    }

    fn finish(self: *Recorder, stored: bool) void {
        self.pending = false;
        if (!stored) {
            var it = self.writing.iterator();
            while (it.next()) |item| if (self.entry(item.key_ptr.*, item.value_ptr.last_seen_ms)) |e| e.addOlder(item.value_ptr.*);
        }
        self.writing.clearRetainingCapacity();
    }
};

// Gateway activity is stored in batches, only for registered gateways, and
// survives a batch that could not be written.
const testing = std.testing;
const uv = @import("uv");
const Gwmp = @import("lorawan").gwmp;
const support = @import("store/test/support.zig");
const registered = "00112233445566aa";

const noon_ms: i64 = 1_798_286_400_000; // 2026-12-26 12:00:00 UTC

fn observedEvent(eui: []const u8, kind: @FieldType(Session.Observed, "kind")) Session.Observed {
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

    f.recorder.seen(observedEvent(registered, .pull_data), noon_ms);
    f.recorder.seen(observedEvent("00000000000000ff", .pull_data), noon_ms);
    f.recorder.poll(1);
    try f.settle();
    try f.expectRow(registered ++ "|alpha|udp://127.0.0.1:40000|2026-12-26 12:00:00.000|2026-12-26 12:00:00.000|-|-|0|0|0");

    // Within the interval nothing is written; afterwards counts accumulate
    // and times that did not change are kept.
    f.recorder.seen(observedEvent(registered, .push_data), noon_ms + 1000);
    f.recorder.received(id, noon_ms + 1000);
    f.recorder.poll(2);
    try testing.expect(!f.recorder.pending);
    f.recorder.poll(1 + flush_interval_ns);
    try f.settle();
    f.recorder.seen(observedEvent(registered, .tx_ack), noon_ms + 2000);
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
    f.recorder.seen(observedEvent(registered, .pull_data), noon_ms);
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
