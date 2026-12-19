//! Class B ping-slot selection and durable downlink recovery helpers.
//! OCaml `lib/lns_runtime/class_b.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Fault = @import("../../../lib/db/lns_storage.zig").Query.Fault;
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");
const Eu868 = @import("../../../lib/lorawan/region/eu868.zig");
const PingSlot = @import("../../../lib/lorawan/crypto/ping_slot.zig");
const TxSchedule = @import("tx_schedule.zig");

const GpsTime = Domain.ClassB.GpsTime;
const ActivationId = Domain.ActivationId;
const TenantId = Domain.TenantId;
const Eui64 = Domain.Eui64;
const DevAddr = Domain.DevAddr;
const TxTag = Domain.TxReservation.Tag;
const TxInterval = Domain.TxReservation.Interval;

pub const Config = struct {
    min_lead_us: i64,
    handoff_lead_us: i64,
    guard_us: i64,
    horizon_periods: i64,
};
pub const max_handoff_lead_us = 4 * Domain.ClassB.beacon_period_us;
pub const ConfigError = error{InvalidConfiguration};

pub fn config(min_lead_us: i64, handoff_lead_us: i64, guard_us: i64, horizon_periods: i64) ConfigError!Config {
    if (guard_us <= 0 or handoff_lead_us > max_handoff_lead_us or handoff_lead_us <= guard_us or min_lead_us <= guard_us or horizon_periods <= 0 or horizon_periods > @divTrunc(std.math.maxInt(i64), Domain.ClassB.beacon_period_us)) return error.InvalidConfiguration;
    return .{ .min_lead_us = min_lead_us, .handoff_lead_us = handoff_lead_us, .guard_us = guard_us, .horizon_periods = horizon_periods };
}

pub const Anchor = struct { gps_us: GpsTime, mono_ns: i64 };
pub const Slot = struct { gps: GpsTime, mono_us: i64, udp_mono_us: i64, arm_us: i64, handoff_ms: i64, outcome_ms: i64 };
pub const frequency_hz = Eu868.default_ping_slot_frequency_hz;
pub const data_rate = Eu868.dataRateOfDr(Eu868.default_ping_slot_dr).?;

pub fn udpRoundingUs(gps_us: i64) i64 {
    return @rem(1_000 - @rem(gps_us, 1_000), 1_000);
}

pub fn slot(cfg: Config, anchor: Anchor, gps: GpsTime) Slot {
    const mono = @divTrunc(anchor.mono_ns, 1_000) +% (gps.toUs() -% anchor.gps_us.toUs());
    const udp = mono +% udpRoundingUs(gps.toUs());
    return .{
        .gps = gps,
        .mono_us = mono,
        .udp_mono_us = udp,
        .arm_us = mono -% cfg.handoff_lead_us,
        .handoff_ms = @divTrunc(mono -% cfg.guard_us, 1_000),
        .outcome_ms = @divTrunc(udp +% 5_000_999, 1_000),
    };
}

const OffsetContext = struct { dev_addr: DevAddr, periodicity: u3 };
fn offset(context: OffsetContext, beacon_time: u32) i64 {
    return PingSlot.offset(beacon_time, context.dev_addr.bits, context.periodicity);
}

/// Enumerates nominal Class B slots inside the configured horizon and
/// before the downlink expiry boundary.
pub fn slots(arena: Allocator, cfg: Config, anchor: Anchor, now_ns: i64, remaining_ms: i64, dev_addr: DevAddr, periodicity: i64) Allocator.Error![]Slot {
    if (periodicity < 0 or periodicity > 7) return &.{};
    const gps_now = anchor.gps_us.toUs() +% @divTrunc(now_ns -% anchor.mono_ns, 1_000);
    const horizon = cfg.horizon_periods *% Domain.ClassB.beacon_period_us;
    const radio_delay = @divTrunc(Domain.ClassB.beacon_delay_us + 999, 1_000) * 1_000;
    const lead = @max(0, cfg.min_lead_us -% radio_delay);
    const context: OffsetContext = .{ .dev_addr = dev_addr, .periodicity = @intCast(periodicity) };
    var after = GpsTime.ofUs(gps_now) orelse return &.{};
    var min_lead = lead;
    var out: std.ArrayList(Slot) = .empty;
    const per_horizon = std.math.mul(i64, cfg.horizon_periods, 128) catch std.math.maxInt(i64);
    const bounded_slots = std.math.add(i64, per_horizon, 128) catch std.math.maxInt(i64);
    const max_slots: usize = std.math.cast(usize, bounded_slots) orelse std.math.maxInt(usize);
    try out.ensureTotalCapacity(arena, max_slots);
    while (Domain.ClassB.nextSlot(context, offset, periodicity, after, min_lead)) |nominal| {
        const nominal_us = nominal.toUs();
        const elapsed = nominal_us +% radio_delay -% gps_now;
        if (elapsed > horizon or @divTrunc(elapsed, 1_000) >= remaining_ms) break;
        const transmit = GpsTime.ofUs(nominal_us +% Domain.ClassB.beacon_delay_us) orelse break;
        out.appendAssumeCapacity(slot(cfg, anchor, transmit));
        after = nominal;
        min_lead = 1;
        if (out.items.len >= max_slots) break;
    }
    return out.items;
}

pub const Work = struct { claim: Store.DownlinkTx.Claimed, remaining_ms: i64, periodicity: i64, gateways: []const Eui64, previous_tx_ms: ?i64 };
pub const Readiness = union(enum) { inactive, queued: Work };
pub const Armed = struct { attempt: i64, queue_id: i64, gateway: Eui64, gps: GpsTime, payload: []const u8, deadline_ms: i64 };
pub const Expiry = struct { dev_eui: Eui64, gateway: Eui64, queue_id: i64, gps: bool, immediate: bool, missed: bool };
pub const Recovery = struct { tenant: TenantId, dev_eui: Eui64, activation: ActivationId };
pub const ImmediateConfig = struct { immediate_slack_us: i64, guard_us: i64 };

fn dbText(s: []const u8) Db.Data {
    return .{ .text = s };
}
fn dbInt(n: i64) Db.Data {
    return .{ .int = n };
}
fn protected(comptime T: type, db: *Store.T, result: anyerror!T) Result(T, Store.Error) {
    return switch (Db.protect(db, T, result)) {
        .ok => |value| .{ .ok = value },
        .err => .{ .err = .unavailable },
    };
}
fn tenantEuiArgs(tenant: TenantId, eui: Eui64) [2]Db.Data {
    return .{ dbText(tenant.toString()), dbText(&eui.toString()) };
}
fn validTenant(raw: []const u8) anyerror!TenantId {
    return TenantId.ofString(raw);
}
fn validEui(raw: []const u8) anyerror!Eui64 {
    return Eui64.ofString(raw);
}

const QueuedRow = struct { id: i64, fport: i64, payload: []const u8, expires: ?i64, periodicity: i64, last: i64, timeout_seconds: i64 };
const queued_reader = struct {
    pub fn read(_: @This(), arena: Allocator, row: *const Db.Rows) Fault!QueuedRow {
        return .{ .id = row.columnInt(0), .fport = row.columnInt(1), .payload = try arena.dupe(u8, row.columnBlob(2)), .expires = if (row.isNull(3)) null else row.columnInt(3), .periodicity = row.columnInt(4), .last = row.columnInt(5), .timeout_seconds = row.columnInt(6) };
    }
}{};

const queued_sql =
    "SELECT q.id,q.fport,q.payload,q.expires_at_ms," ++
    "coalesce(b.ping_slot_periodicity,p.ping_slot_periodicity,7)," ++
    "b.last_class_b_uplink_ms,coalesce(p.class_b_timeout_s,7200) " ++
    "FROM downlink_queue q JOIN devices d USING (tenant_id,dev_eui) " ++
    "JOIN device_profiles p ON p.tenant_id=d.tenant_id AND p.id=d.device_profile_id " ++
    "JOIN device_class_b_state b ON b.tenant_id=q.tenant_id AND b.activation_id=?1 " ++
    "WHERE q.tenant_id=?2 AND q.dev_eui=?3 AND d.enabled=1 AND p.device_class='B' " ++
    "AND b.class_b_bit=1 AND q.status='queued' AND q.fport IS NOT NULL AND " ++
    "q.ack_required=0 AND (q.activation_id IS NULL OR q.activation_id=?1) " ++
    "AND (q.expires_at_ms IS NULL OR q.expires_at_ms>?4) AND NOT EXISTS " ++
    "(SELECT 1 FROM downlink_attempts a JOIN downlink_queue i ON i.tenant_id=a.tenant_id " ++
    "AND i.id=a.downlink_id WHERE a.tenant_id=q.tenant_id AND i.dev_eui=q.dev_eui " ++
    "AND a.gps_time_us IS NOT NULL AND a.status IN ('planned','submitted')) " ++
    "ORDER BY q.priority='high' DESC,q.created_at_ms,q.id LIMIT 1";

fn queryQueued(arena: Allocator, db: *Store.T, tenant: TenantId, dev_eui: Eui64, activation: ActivationId, now_ms: i64) anyerror!Readiness {
    const args = [_]Db.Data{ dbInt(activation.toInt64()), dbText(tenant.toString()), dbText(&dev_eui.toString()), dbInt(now_ms) };
    const candidates = try @import("../../../lib/db/lns_storage.zig").Query.collect(QueuedRow, arena, db, queued_sql, &args, queued_reader);
    if (candidates.len != 1) return .inactive;
    const q = candidates[0];
    if (!Domain.ClassB.Mode.eligible(.b, q.last, q.timeout_seconds *% 1_000, q.periodicity, now_ms)) return .inactive;
    const gateways = try loadGateways(arena, db, tenant, activation);
    const previous = try loadPreviousTx(arena, db, tenant, activation);
    const expires_remaining = if (q.expires) |at| at -% now_ms else std.math.maxInt(i64);
    const mode_remaining = q.timeout_seconds *% 1_000 -% (now_ms -% q.last);
    return .{ .queued = .{
        .claim = .{ .id = q.id, .fport = q.fport, .payload = q.payload, .ack_required = false },
        .remaining_ms = @min(expires_remaining, mode_remaining +% 1),
        .periodicity = q.periodicity,
        .gateways = gateways,
        .previous_tx_ms = previous,
    } };
}

fn loadGateways(arena: Allocator, db: *Store.T, tenant: TenantId, activation: ActivationId) anyerror![]const Eui64 {
    const sql = "SELECT r.gateway_eui FROM uplink_receptions r JOIN gateways g USING (tenant_id,gateway_eui) LEFT JOIN gateway_status s USING (tenant_id,gateway_eui) WHERE r.tenant_id=?1 AND r.uplink_id=(SELECT max(id) FROM uplink_frames WHERE tenant_id=?1 AND activation_id=?2) AND g.enabled=1 AND g.class_b_downlink=1 AND coalesce(s.gps_locked,1)=1 ORDER BY r.rowid";
    const args = [_]Db.Data{ dbText(tenant.toString()), dbInt(activation.toInt64()) };
    const reader = struct {
        pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Eui64 {
            return Eui64.ofString(row.columnText(0)) catch return error.Db;
        }
    }{};
    return @import("../../../lib/db/lns_storage.zig").Query.collect(Eui64, arena, db, sql, &args, reader);
}
fn loadPreviousTx(arena: Allocator, db: *Store.T, tenant: TenantId, activation: ActivationId) anyerror!?i64 {
    const args = [_]Db.Data{ dbText(tenant.toString()), dbInt(activation.toInt64()) };
    var rows = try db.query("SELECT max(a.deadline_monotonic_ms - 5000) FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE a.tenant_id=?1 AND q.activation_id=?2 AND q.fport IS NOT NULL AND a.status IN ('planned','submitted','accepted')", &args);
    defer rows.deinit();
    if (!(try rows.next())) return error.MissingClassBTransmissionCutoff;
    _ = arena;
    return if (rows.isNull(0)) null else rows.columnInt(0);
}

pub fn queued(arena: Allocator, db: *Store.T, tenant: TenantId, dev_eui: Eui64, activation: ActivationId, now_ms: i64) Result(Readiness, Store.Error) {
    return protected(Readiness, db, queryQueued(arena, db, tenant, dev_eui, activation, now_ms));
}

pub fn armed(arena: Allocator, db: *Store.T, tenant: TenantId, dev_eui: Eui64) Result(?Armed, Store.Error) {
    const args = tenantEuiArgs(tenant, dev_eui);
    const reader = struct {
        pub fn read(_: @This(), arena_: Allocator, row: *const Db.Rows) Fault!Armed {
            return .{
                .attempt = row.columnInt(0),
                .queue_id = row.columnInt(1),
                .gateway = Eui64.ofString(row.columnText(2)) catch return error.Db,
                .gps = GpsTime.ofUs(row.columnInt(3)) orelse return error.Db,
                .payload = try arena_.dupe(u8, row.columnBlob(4)),
                .deadline_ms = row.columnInt(5),
            };
        }
    }{};
    const rows = @import("../../../lib/db/lns_storage.zig").Query.collect(Armed, arena, db, "SELECT a.id,q.id,a.gateway_eui,a.gps_time_us,a.phy_payload,a.handoff_deadline_monotonic_ms FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE q.tenant_id=?1 AND q.dev_eui=?2 AND a.gps_time_us IS NOT NULL AND a.status='planned' LIMIT 1", &args, reader);
    const values = protected([]Armed, db, rows);
    return switch (values) {
        .err => .{ .err = .unavailable },
        .ok => |items| .{ .ok = if (items.len == 0) null else items[0] },
    };
}

const recovery_reader = struct {
    pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Recovery {
        return .{ .tenant = TenantId.ofString(row.columnText(0)) catch return error.Db, .dev_eui = Eui64.ofString(row.columnText(1)) catch return error.Db, .activation = ActivationId.ofInt64(row.columnInt(2)) catch return error.Db };
    }
}{};
pub fn recover(arena: Allocator, db: *Store.T) Result([]const Recovery, Store.Error) {
    const rows = @import("../../../lib/db/lns_storage.zig").Query.collect(Recovery, arena, db, "SELECT q.tenant_id,q.dev_eui,q.activation_id FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE a.gps_time_us IS NOT NULL AND a.status='planned'", &.{}, recovery_reader);
    return protected([]const Recovery, db, rows);
}

pub fn active(db: *Store.T, tenant: TenantId, dev_eui: Eui64) Result(?Domain.Resolution.Candidate, Store.Error) {
    const args = tenantEuiArgs(tenant, dev_eui);
    var rows = db.query("SELECT s.activation_id,s.dev_addr FROM device_sessions s JOIN device_activations a USING (tenant_id,activation_id) WHERE s.tenant_id=?1 AND s.dev_eui=?2 AND s.active=1 AND a.ended_at IS NULL LIMIT 1", &args) catch return .{ .err = .unavailable };
    defer rows.deinit();
    const exists = rows.next() catch return .{ .err = .unavailable };
    if (!exists) return .{ .ok = null };
    const activation = ActivationId.ofInt64(rows.columnInt(0)) catch return .{ .err = .unavailable };
    const dev_addr = DevAddr.ofInt32(@bitCast(@as(u32, @truncate(@as(u64, @bitCast(rows.columnInt(1)))))));
    return .{ .ok = .{ .tenant_id = tenant, .dev_eui = dev_eui, .activation_id = activation, .dev_addr = dev_addr } };
}

pub fn finished(arena: Allocator, db: *Store.T, tenant: TenantId, attempt_id: i64) Result(?Expiry, Store.Error) {
    const args = [_]Db.Data{ dbText(tenant.toString()), dbInt(attempt_id) };
    const reader = struct {
        pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Expiry {
            return .{ .dev_eui = Eui64.ofString(row.columnText(0)) catch return error.Db, .gateway = Eui64.ofString(row.columnText(1)) catch return error.Db, .queue_id = row.columnInt(2), .gps = row.columnInt(3) != 0, .immediate = row.columnInt(4) != 0, .missed = false };
        }
    }{};
    const rows = @import("../../../lib/db/lns_storage.zig").Query.collect(Expiry, arena, db, "SELECT q.dev_eui,a.gateway_eui,q.id,a.gps_time_us IS NOT NULL,a.immediate IS 1 FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE a.tenant_id=?1 AND a.id=?2", &args, reader);
    const values = protected([]Expiry, db, rows);
    return switch (values) {
        .err => .{ .err = .unavailable },
        .ok => |items| .{ .ok = if (items.len == 0) null else items[0] },
    };
}

fn nameRate(rate: GatewayCore.DataRate, buffer: []u8) []const u8 {
    return switch (rate) {
        .lora => |l| std.fmt.bufPrint(buffer, "SF{d}BW{d}", .{ l.spreading_factor, @divTrunc(l.bandwidth_hz, 1_000) }) catch unreachable,
        .fsk => |f| std.fmt.bufPrint(buffer, "{d}", .{f.bitrate}) catch unreachable,
    };
}
fn rateFromName(raw: []const u8) GatewayCore.DataRate {
    for (0..8) |i| {
        const rate: GatewayCore.DataRate = if (i < 6)
            .{ .lora = .{ .spreading_factor = 12 - @as(i64, @intCast(i)), .bandwidth_hz = 125_000 } }
        else if (i == 6)
            .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 250_000 } }
        else
            .{ .fsk = .{ .bitrate = 50_000 } };
        var buffer: [32]u8 = undefined;
        if (std.mem.eql(u8, raw, nameRate(rate, &buffer))) return rate;
    }
    return data_rate;
}

pub fn reservations(arena: Allocator, db: *Store.T, gateway: Eui64, tenant: TenantId, anchor: ?Anchor, guard_us: i64, immediate: ImmediateConfig, now_mono_ms: i64) Result([]const TxInterval, Store.Error) {
    const args = [_]Db.Data{ dbText(&gateway.toString()), dbText(tenant.toString()), dbInt(now_mono_ms) };
    var rows = db.query("SELECT a.tenant_id,a.downlink_id,a.deadline_monotonic_ms,a.gps_time_us,length(a.phy_payload),a.data_rate,a.immediate IS 1,a.handoff_deadline_monotonic_ms FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE a.gateway_eui=?1 AND a.tenant_id=?2 AND ((a.status='planned' AND q.status='scheduled') OR (a.status='submitted' AND q.status='sent') OR (a.status='accepted' AND a.deadline_monotonic_ms>?3)) ORDER BY a.deadline_monotonic_ms DESC LIMIT 1025", &args) catch return .{ .err = .unavailable };
    defer rows.deinit();
    var result: std.ArrayList(TxInterval) = .empty;
    while (rows.next() catch return .{ .err = .unavailable }) {
        const item_tenant = TenantId.ofString(rows.columnText(0)) catch return .{ .err = .unavailable };
        const tag: TxTag = .{ .tenant = item_tenant, .attempt = rows.columnInt(1) };
        const rate = rateFromName(rows.columnText(5));
        const length = rows.columnInt(4);
        if (rows.columnInt(6) == 1) {
            const handoff = rows.columnInt(7) *% 1_000 -% immediate.immediate_slack_us;
            const airtime = TxSchedule.airtimeUs(rate, length);
            result.append(arena, .{ .start = handoff, .stop = handoff +% immediate.immediate_slack_us +% airtime +% immediate.guard_us, .tag = tag }) catch return .{ .err = .unavailable };
            continue;
        }
        const upper = (rows.columnInt(2) -% 5_000) *% 1_000;
        const gps = if (rows.isNull(3)) null else rows.columnInt(3);
        const udp_delay = if (gps) |us| udpRoundingUs(us) else 0;
        const lower = upper -% (999 +% udp_delay);
        var start = lower;
        if (anchor) |a| if (gps) |gps_us| {
            const mapped = @divTrunc(a.mono_ns, 1_000) +% (gps_us -% a.gps_us.toUs());
            if (mapped >= lower and mapped <= upper) start = mapped;
        };
        const guard = guard_us +% (upper -% start);
        result.append(arena, TxSchedule.interval(start, guard, rate, length, tag)) catch return .{ .err = .unavailable };
    }
    return .{ .ok = result.items };
}

pub fn expiring(arena: Allocator, db: *Store.T, tenant: TenantId, now_ms: i64, now_mono_ms: i64) Result([]const Expiry, Store.Error) {
    const args = [_]Db.Data{ dbText(tenant.toString()), dbInt(now_mono_ms), dbInt(now_ms) };
    const reader = struct {
        pub fn read(_: @This(), _: Allocator, row: *const Db.Rows) Fault!Expiry {
            return .{ .dev_eui = Eui64.ofString(row.columnText(0)) catch return error.Db, .gateway = Eui64.ofString(row.columnText(1)) catch return error.Db, .queue_id = row.columnInt(2), .gps = row.columnInt(3) != 0, .missed = row.columnInt(4) != 0, .immediate = row.columnInt(5) != 0 };
        }
    }{};
    const rows = @import("../../../lib/db/lns_storage.zig").Query.collect(Expiry, arena, db, "SELECT q.dev_eui,a.gateway_eui,q.id,a.gps_time_us IS NOT NULL,a.status='planned',a.immediate IS 1 FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE a.tenant_id=?1 AND ((a.status='planned' AND q.status='scheduled' AND (a.handoff_deadline_monotonic_ms<=?2 OR q.expires_at_ms<=?3 OR q.ack_expires_at_ms<=?3)) OR (a.status='submitted' AND a.deadline_monotonic_ms<=?2))", &args, reader);
    return protected([]const Expiry, db, rows);
}

pub fn recoveredArmUs(cfg: Config, deadline_ms: i64) i64 {
    return deadline_ms *% 1_000 +% cfg.guard_us -% cfg.handoff_lead_us;
}

pub fn currentMode(db: *Store.T, tenant: TenantId, dev_eui: Eui64, attempt_id: i64, now_ms: i64) Result(bool, Store.Error) {
    const args = [_]Db.Data{ dbText(tenant.toString()), dbText(&dev_eui.toString()), dbInt(attempt_id) };
    var rows = db.query("SELECT b.last_class_b_uplink_ms,coalesce(p.class_b_timeout_s,7200),coalesce(b.ping_slot_periodicity,p.ping_slot_periodicity,7) FROM downlink_attempts t JOIN downlink_queue q ON q.tenant_id=t.tenant_id AND q.id=t.downlink_id JOIN devices d ON d.tenant_id=q.tenant_id AND d.dev_eui=q.dev_eui JOIN device_profiles p ON p.tenant_id=d.tenant_id AND p.id=d.device_profile_id JOIN device_class_b_state b ON b.tenant_id=q.tenant_id AND b.activation_id=q.activation_id JOIN device_activations a ON a.tenant_id=q.tenant_id AND a.activation_id=q.activation_id JOIN tenants u ON u.tenant_id=q.tenant_id WHERE t.tenant_id=?1 AND q.dev_eui=?2 AND t.id=?3 AND t.status='planned' AND d.enabled=1 AND u.enabled=1 AND a.ended_at IS NULL AND b.class_b_bit=1 AND p.device_class='B' AND b.last_class_b_uplink_ms IS NOT NULL", &args) catch return .{ .err = .unavailable };
    defer rows.deinit();
    const exists = rows.next() catch return .{ .err = .unavailable };
    if (!exists) return .{ .ok = false };
    return .{ .ok = Domain.ClassB.Mode.eligible(.b, rows.columnInt(0), rows.columnInt(1) *% 1_000, rows.columnInt(2), now_ms) };
}

// PORT STATUS
// source: lib/lns_runtime/class_b.ml
// status: slot selection, downlink work/recovery queries, reservation recovery,
// expiry, mode validation and arm deadline ported.
