//! Class C immediate downlink plans and durable work queries.
//! OCaml `lib/lns_runtime/class_c.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Query = @import("../../../lib/db/lns_storage.zig").Query;
const Fault = Query.Fault;
const Eu868 = @import("../../../lib/lorawan/region/eu868.zig");

const TenantId = Domain.TenantId;
const Eui64 = Domain.Eui64;
const ActivationId = Domain.ActivationId;
const DevAddr = Domain.DevAddr;
const TxTag = Domain.TxReservation.Tag;
const TxInterval = Domain.TxReservation.Interval;
const Decision = Domain.ClassC;

pub const Config = struct { immediate_slack_us: i64, rx1_hold_us: i64, guard_us: i64 };
pub const default_immediate_slack_us: i64 = 500_000;
pub const default_rx1_hold_us: i64 = 300_000;
pub const ConfigError = error{InvalidConfiguration};

pub fn config(immediate_slack_us: i64, rx1_hold_us: i64, guard_us: i64) ConfigError!Config {
    if (immediate_slack_us < 0 or rx1_hold_us < 0 or guard_us <= 0) return error.InvalidConfiguration;
    return .{ .immediate_slack_us = immediate_slack_us, .rx1_hold_us = rx1_hold_us, .guard_us = guard_us };
}

pub const frequency_hz = Domain.JoinPolicy.rx2.frequency_hz;
pub const data_rate = Eu868.dataRateOfDr(Domain.JoinPolicy.rx2.dr).?;
pub const Plan = struct { handoff_us: i64, interval: TxInterval, handoff_deadline_ms: i64, outcome_deadline_ms: i64 };

fn ceilDiv(a: i64, b: i64) i64 {
    return @divTrunc(a +% (b -% 1), b);
}

pub fn plan(cfg: Config, now_us: i64, airtime_us: i64, tag: TxTag) Plan {
    const handoff_deadline = ceilDiv(now_us +% cfg.immediate_slack_us, 1_000);
    const handoff = handoff_deadline *% 1_000 -% cfg.immediate_slack_us;
    const interval = Decision.reservation(handoff, cfg.immediate_slack_us, airtime_us, cfg.guard_us, tag);
    const outcome_deadline = ceilDiv(Decision.outcomeTimeout(handoff, cfg.immediate_slack_us, airtime_us), 1_000);
    return .{ .handoff_us = handoff, .interval = interval, .handoff_deadline_ms = handoff_deadline, .outcome_deadline_ms = outcome_deadline };
}

pub fn recoveredInterval(cfg: Config, handoff_deadline_ms: i64, airtime_us: i64, tag: TxTag) TxInterval {
    const handoff = handoff_deadline_ms *% 1_000 -% cfg.immediate_slack_us;
    return Decision.reservation(handoff, cfg.immediate_slack_us, airtime_us, cfg.guard_us, tag);
}

pub const Uplink = struct { received_us: i64, rx1_delay_us: i64, rx1_airtime_us: ?i64 };
pub fn hold(cfg: Config, uplink: Uplink) Decision.Rx1Hold {
    return Decision.rx1Hold(uplink.received_us, uplink.rx1_delay_us, cfg.guard_us, cfg.rx1_hold_us, uplink.rx1_airtime_us);
}

pub const Work = struct { claim: Store.DownlinkTx.Claimed, remaining_ms: i64, gateways: []const Eui64 };
pub const ProfileClass = Decision.ProfileClass;
pub const Unsent = struct { tenant: TenantId, attempt: i64 };
pub const Recovery = struct { tenant: TenantId, dev_eui: Eui64 };

fn text(value: []const u8) Db.Data {
    return .{ .text = value };
}
fn int(value: i64) Db.Data {
    return .{ .int = value };
}
fn tenantEuiArgs(tenant: TenantId, eui: Eui64) [2]Db.Data {
    return .{ text(tenant.toString()), text(&eui.toString()) };
}
fn protected(comptime T: type, db: *Store.T, result: anyerror!T) Result(T, Store.Error) {
    return switch (Db.protect(db, T, result)) {
        .ok => |value| .{ .ok = value },
        .err => .{ .err = .unavailable },
    };
}

const QueueRow = struct { id: i64, fport: i64, payload: []const u8, expires: ?i64 };
const queue_reader = struct {
    pub fn read(_: @This(), arena: Allocator, row: *const Db.Rows) Fault!QueueRow {
        return .{ .id = row.columnInt(0), .fport = row.columnInt(1), .payload = try arena.dupe(u8, row.columnBlob(2)), .expires = if (row.isNull(3)) null else row.columnInt(3) };
    }
}{};

fn queryQueued(arena: Allocator, db: *Store.T, tenant: TenantId, dev_eui: Eui64, activation: ActivationId, now_ms: i64) anyerror!?Work {
    const args = [_]Db.Data{ text(tenant.toString()), text(&dev_eui.toString()), int(activation.toInt64()), int(now_ms) };
    const candidates = try Query.collect(QueueRow, arena, db, "SELECT q.id,q.fport,q.payload,q.expires_at_ms FROM downlink_queue q JOIN devices d ON d.tenant_id=q.tenant_id AND d.dev_eui=q.dev_eui JOIN device_profiles p ON p.tenant_id=d.tenant_id AND p.id=d.device_profile_id JOIN tenants u ON u.tenant_id=q.tenant_id WHERE q.tenant_id=?1 AND q.dev_eui=?2 AND d.enabled=1 AND u.enabled=1 AND p.device_class='C' AND q.status='queued' AND q.fport IS NOT NULL AND q.ack_required=0 AND (q.activation_id IS NULL OR q.activation_id=?3) AND (q.expires_at_ms IS NULL OR q.expires_at_ms>?4) AND EXISTS (SELECT 1 FROM device_sessions s JOIN device_activations a USING (tenant_id,activation_id) WHERE s.tenant_id=?1 AND s.activation_id=?3 AND s.dev_eui=?2 AND s.active=1 AND a.ended_at IS NULL) AND EXISTS (SELECT 1 FROM uplink_frames f WHERE f.tenant_id=?1 AND f.activation_id=?3) AND NOT EXISTS (SELECT 1 FROM downlink_attempts a JOIN downlink_queue i ON i.tenant_id=a.tenant_id AND i.id=a.downlink_id WHERE a.tenant_id=?1 AND i.dev_eui=?2 AND a.immediate IS 1 AND a.status IN ('planned','submitted')) ORDER BY q.priority='high' DESC,q.created_at_ms,q.id LIMIT 1", &args, queue_reader);
    if (candidates.len == 0) return null;
    const q = candidates[0];
    const gateways = try loadGateways(arena, db, tenant, activation);
    return .{ .claim = .{ .id = q.id, .fport = q.fport, .payload = q.payload, .ack_required = false }, .remaining_ms = if (q.expires) |expires| expires -% now_ms else std.math.maxInt(i64), .gateways = gateways };
}

fn loadGateways(arena: Allocator, db: *Store.T, tenant: TenantId, activation: ActivationId) anyerror![]const Eui64 {
    const args = [_]Db.Data{ text(tenant.toString()), int(activation.toInt64()) };
    const reader = struct {
        pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Eui64 {
            return Eui64.ofString(row.columnText(0)) catch return error.Db;
        }
    }{};
    return Query.collect(Eui64, arena, db, "SELECT r.gateway_eui FROM uplink_receptions r JOIN gateways g USING (tenant_id,gateway_eui) WHERE r.tenant_id=?1 AND r.uplink_id=(SELECT max(id) FROM uplink_frames WHERE tenant_id=?1 AND activation_id=?2) AND g.enabled=1 ORDER BY r.rowid", &args, reader);
}

pub fn queued(arena: Allocator, db: *Store.T, tenant: TenantId, dev_eui: Eui64, activation: ActivationId, now_ms: i64) Result(?Work, Store.Error) {
    return protected(?Work, db, queryQueued(arena, db, tenant, dev_eui, activation, now_ms));
}

pub fn profileClass(arena: Allocator, db: *Store.T, tenant: TenantId, dev_eui: Eui64) Result(?ProfileClass, Store.Error) {
    const args = tenantEuiArgs(tenant, dev_eui);
    var rows = db.query("SELECT p.device_class FROM devices d JOIN device_profiles p ON p.tenant_id=d.tenant_id AND p.id=d.device_profile_id WHERE d.tenant_id=?1 AND d.dev_eui=?2 AND d.enabled=1", &args) catch return .{ .err = .unavailable };
    defer rows.deinit();
    if (!(rows.next() catch return .{ .err = .unavailable })) return .{ .ok = null };
    const class = rows.columnText(0);
    _ = arena;
    if (std.mem.eql(u8, class, "A")) return .{ .ok = .a };
    if (std.mem.eql(u8, class, "B")) return .{ .ok = .b };
    if (std.mem.eql(u8, class, "C")) return .{ .ok = .c };
    return .{ .err = .unavailable };
}

const unsent_reader = struct {
    pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Unsent {
        return .{ .tenant = TenantId.ofString(row.columnText(0)) catch return error.Db, .attempt = row.columnInt(1) };
    }
}{};
pub fn unsent(arena: Allocator, db: *Store.T) Result([]const Unsent, Store.Error) {
    return protected([]const Unsent, db, Query.collect(Unsent, arena, db, "SELECT tenant_id,id FROM downlink_attempts WHERE immediate IS 1 AND status='planned' ORDER BY id", &.{}, unsent_reader));
}

const recovery_reader = struct {
    pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Recovery {
        return .{ .tenant = TenantId.ofString(row.columnText(0)) catch return error.Db, .dev_eui = Eui64.ofString(row.columnText(1)) catch return error.Db };
    }
}{};
pub fn recover(arena: Allocator, db: *Store.T, now_ms: i64) Result([]const Recovery, Store.Error) {
    return protected([]const Recovery, db, Query.collect(Recovery, arena, db, "SELECT DISTINCT s.tenant_id,s.dev_eui FROM device_sessions s JOIN device_activations a ON a.tenant_id=s.tenant_id AND a.activation_id=s.activation_id JOIN devices d ON d.tenant_id=s.tenant_id AND d.dev_eui=s.dev_eui JOIN device_profiles p ON p.tenant_id=d.tenant_id AND p.id=d.device_profile_id JOIN tenants u ON u.tenant_id=s.tenant_id WHERE s.active=1 AND a.ended_at IS NULL AND d.enabled=1 AND u.enabled=1 AND p.device_class='C' AND EXISTS (SELECT 1 FROM uplink_frames f WHERE f.tenant_id=s.tenant_id AND f.activation_id=s.activation_id) AND EXISTS (SELECT 1 FROM downlink_queue q WHERE q.tenant_id=s.tenant_id AND q.dev_eui=s.dev_eui AND q.status='queued' AND q.fport IS NOT NULL AND q.ack_required=0 AND (q.activation_id IS NULL OR q.activation_id=s.activation_id) AND (q.expires_at_ms IS NULL OR q.expires_at_ms>?1)) ORDER BY s.tenant_id,s.dev_eui", &.{int(now_ms)}, recovery_reader));
}

const ready_reader = struct {
    tenant: TenantId,
    pub fn read(self: @This(), _: Allocator, row: *const Db.Rows) Fault!Domain.Resolution.Candidate {
        return .{ .tenant_id = self.tenant, .dev_eui = Eui64.ofString(row.columnText(0)) catch return error.Db, .activation_id = ActivationId.ofInt64(row.columnInt(1)) catch return error.Db, .dev_addr = DevAddr.ofInt32(@bitCast(@as(u32, @truncate(@as(u64, @bitCast(row.columnInt(2))))))) };
    }
};
pub fn ready(arena: Allocator, db: *Store.T, tenant: TenantId, gateway: Eui64, now_ms: i64) Result([]const Domain.Resolution.Candidate, Store.Error) {
    const args = [_]Db.Data{ text(tenant.toString()), text(&gateway.toString()), int(now_ms) };
    const reader: ready_reader = .{ .tenant = tenant };
    return protected([]const Domain.Resolution.Candidate, db, Query.collect(Domain.Resolution.Candidate, arena, db, "SELECT s.dev_eui,s.activation_id,s.dev_addr FROM device_sessions s JOIN device_activations a ON a.tenant_id=s.tenant_id AND a.activation_id=s.activation_id JOIN devices d ON d.tenant_id=s.tenant_id AND d.dev_eui=s.dev_eui JOIN tenants u ON u.tenant_id=s.tenant_id WHERE s.tenant_id=?1 AND s.active=1 AND a.ended_at IS NULL AND d.enabled=1 AND u.enabled=1 AND EXISTS (SELECT 1 FROM downlink_queue q WHERE q.tenant_id=?1 AND q.dev_eui=s.dev_eui AND q.status='queued' AND (q.activation_id IS NULL OR q.activation_id=s.activation_id) AND (q.expires_at_ms IS NULL OR q.expires_at_ms>?3) AND (q.ack_expires_at_ms IS NULL OR q.ack_expires_at_ms>?3)) AND EXISTS (SELECT 1 FROM uplink_receptions r WHERE r.tenant_id=?1 AND r.gateway_eui=?2 AND r.uplink_id=(SELECT max(f.id) FROM uplink_frames f WHERE f.tenant_id=?1 AND f.activation_id=s.activation_id)) ORDER BY s.dev_eui", &args, reader));
}

// PORT STATUS
// source: lib/lns_runtime/class_c.ml
// status: planning, RX1 holds, Class C queue/readiness and recovery helpers ported.
