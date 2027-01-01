//! OCaml `Lns_store.Downlink_tx`: the downlink queue, attempts and their
//! application outcome events.

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const payload_refs = @import("payload_refs.zig");
const uplink_tx = @import("uplink_tx.zig");
const Db = common.Db;
const Data = common.Data;
const Error = common.Error;
const Fault = common.Fault;
const Failure = common.Failure;
const domain = common.domain;
const yojson = common.yojson;
const parse = @import("compat").parse;
const TenantId = domain.TenantId;
const ActivationId = domain.ActivationId;
const CorrelationId = domain.CorrelationId;
const Revision = domain.Revision;
const Eui64 = domain.Eui64;
const PayloadSchemaRef = domain.PayloadSchemaRef;
const DownlinkQueue = domain.DownlinkQueue;
const Attempt = domain.Attempt;
const Rx1Plan = domain.Rx1Plan;
const GpsTime = domain.ClassB.GpsTime;
const DataRate = @import("lorawan").gateway_core.DataRate;

pub const Priority = enum {
    normal,
    high,

    pub fn wire(self: Priority) []const u8 {
        return @tagName(self);
    }
};

pub const Request = struct {
    correlation_id: CorrelationId,
    dev_eui: Eui64,
    fport: i64,
    payload: []const u8,
    priority: Priority,
    expires_at_ms: ?i64,
};

pub const MacOnly = struct {
    uplink_id: i64,
    fopts: []const u8,
    /// Uses the same monotonic time base as the attempt plan.
    handoff_deadline_ms: i64,
};

pub const Claimed = struct {
    id: i64,
    fport: ?i64,
    payload: []const u8,
    ack_required: bool,
    fopts: []const u8 = "",
    withdrawn: ?Withdrawn = null,
};

pub const Plan = struct {
    gateway: Eui64,
    radio: Rx1Plan,
    coding_rate: []const u8,
    power_dbm: i64,
    handoff_deadline_ms: i64,
    outcome_deadline_ms: i64,
};

pub const Committed = struct { attempt_id: i64, version: Revision };

pub const AttemptTiming = union(enum) {
    rx1: Rx1Plan.Timing,
    gps: GpsTime,
    immediate,
};

fn scope(arena: Allocator, tenant: TenantId, id: i64) Allocator.Error![2]Data {
    return .{ Db.text(try common.tenantText(arena, tenant)), Db.int(id) };
}

fn transition(state: DownlinkQueue, event: DownlinkQueue.Event) error{ InvalidTransition, CounterExhausted }!DownlinkQueue {
    return state.transition(event) catch |e| switch (e) {
        error.IllegalTransition => error.InvalidTransition,
        error.InvalidCounter => error.CounterExhausted,
    };
}

fn advance(db: *Db, state: DownlinkQueue, event: DownlinkQueue.Event) error{Db}!DownlinkQueue {
    return transition(state, event) catch common.storageFail(db, "invalid persisted value");
}

/// Rebuild an active queue state from its persisted status; terminal
/// states are null.
fn restore(db: *Db, status: []const u8, counter: ?i64) error{Db}!?DownlinkQueue {
    const eq = std.mem.eql;
    const queued = DownlinkQueue.queued;
    if (counter == null) {
        if (eq(u8, status, "queued")) return queued;
        if (eq(u8, status, "claimed")) return try advance(db, queued, .claim);
    } else {
        const scheduled = try advance(db, try advance(db, queued, .claim), .{ .schedule = counter.? });
        if (eq(u8, status, "scheduled")) return scheduled;
        if (eq(u8, status, "sent")) return try advance(db, scheduled, .send);
    }
    for ([_][]const u8{ "acknowledged", "failed", "expired", "cancelled" }) |terminal|
        if (eq(u8, status, terminal)) return null;
    return common.storageFail(db, "invalid persisted downlink state");
}

const StateRow = struct {
    state: ?DownlinkQueue,
    activation: ?i64,
    expiry: ?i64,
    ack_expiry: ?i64,
    fport: ?i64,
};

const state_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!StateRow {
        return .{
            .state = try restore(rows.db, rows.columnText(0), common.optionalNumber(rows, 1)),
            .activation = common.optionalNumber(rows, 2),
            .expiry = common.optionalNumber(rows, 3),
            .ack_expiry = common.optionalNumber(rows, 4),
            .fport = common.optionalNumber(rows, 5),
        };
    }
}{};

fn stateAndActivation(db: *Db, arena: Allocator, tenant: TenantId, id: i64) Failure!StateRow {
    const args = try scope(arena, tenant, id);
    return common.one(StateRow, try common.collect(StateRow, arena, db, "SELECT status, frame_counter, activation_id, expires_at_ms, " ++
        "ack_expires_at_ms, fport FROM downlink_queue WHERE tenant_id = ? AND id " ++
        "= ?", &args, state_reader));
}

fn statusName(state: DownlinkQueue) []const u8 {
    return @tagName(state.status);
}

fn setStatus(db: *Db, arena: Allocator, tenant: TenantId, id: i64, state: DownlinkQueue) Fault!void {
    const s = try scope(arena, tenant, id);
    try db.run("UPDATE downlink_queue SET status = ? WHERE tenant_id = ? AND id = ?", &.{ Db.text(statusName(state)), s[0], s[1] });
}

const Terminal = struct {
    app_id: []const u8,
    device: []const u8,
    activation: []const u8,
    addr: i64,
    correlation_id: []const u8,
    counter: ?i64,
};

const terminal_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Terminal {
        return .{
            .app_id = try arena.dupe(u8, rows.columnText(0)),
            .device = try arena.dupe(u8, rows.columnText(1)),
            .activation = try arena.dupe(u8, rows.columnText(2)),
            .addr = rows.columnInt(3),
            .correlation_id = try arena.dupe(u8, rows.columnText(4)),
            .counter = common.optionalNumber(rows, 5),
        };
    }
}{};

/// Only application downlinks with an activation have an event identity.
/// Radio-only ACK and MAC responses have no application correlation ID.
fn publishTerminal(db: *Db, arena: Allocator, tenant: TenantId, id: i64, now_ms: i64, status: []const u8, code: ?[]const u8) Fault!void {
    const args = try scope(arena, tenant, id);
    const found = try common.collect(Terminal, arena, db,
        \\SELECT p.application_id, q.dev_eui, a.activation_id, a.dev_addr,
        \\               q.correlation_id, q.frame_counter
        \\        FROM downlink_queue q JOIN devices d USING (tenant_id, dev_eui)
        \\        JOIN device_profiles p ON p.tenant_id = d.tenant_id AND p.id = d.device_profile_id
        \\        JOIN device_activations a ON a.tenant_id = q.tenant_id AND a.activation_id = q.activation_id
        \\        WHERE q.tenant_id = ? AND q.id = ?
        \\          AND q.fport IS NOT NULL AND q.correlation_id IS NOT NULL
    , &args, terminal_reader);
    for (found) |t| {
        // The queue accepts printable client correlations, while the event
        // stream uses positive integer trace IDs. Use the durable downlink
        // ID for a client label that has no integer form.
        const correlation_id = if (parse.int64OfString(t.correlation_id)) |c| (if (c > 0) c else id) else id;
        const id_text = try common.decimal(arena, id);
        var members: std.ArrayList(yojson.Value.Member) = .empty;
        try members.appendSlice(arena, &.{
            .{ .key = "version", .value = .{ .int = 1 } },
            .{ .key = "event_id", .value = .{ .string = try std.mem.concat(arena, u8, &.{ "downlink-", id_text }) } },
            .{ .key = "dev_eui", .value = .{ .string = t.device } },
            .{ .key = "activation_id", .value = .{ .string = t.activation } },
            .{ .key = "dev_addr", .value = .{ .string = try std.fmt.allocPrint(arena, "{x:0>8}", .{@as(u64, @bitCast(t.addr))}) } },
            .{ .key = "downlink_id", .value = .{ .string = id_text } },
            .{ .key = "status", .value = .{ .string = status } },
        });
        if (t.counter) |n| try members.append(arena, .{ .key = "frame_counter", .value = .{ .intlit = try common.decimal(arena, n) } });
        if (code) |c| try members.append(arena, .{ .key = "tx_ack_code", .value = .{ .string = c } });
        const payload_json = try common.jsonString(db, arena, .{ .assoc = members.items });
        _ = try common.insertApplicationEvent(db, arena, now_ms, args[0].text, t.app_id, correlation_id, "application.downlink", payload_json);
    }
}

fn setTerminal(db: *Db, arena: Allocator, tenant: TenantId, id: i64, now_ms: i64, code: ?[]const u8, state: DownlinkQueue) Fault!void {
    try setStatus(db, arena, tenant, id, state);
    try publishTerminal(db, arena, tenant, id, now_ms, statusName(state), code);
}

fn failClaimBody(db: *Db, arena: Allocator, tenant: TenantId, id: i64, now_ms: i64) Failure!void {
    const row = stateAndActivation(db, arena, tenant, id) catch |e| return if (e == error.NotFound) {} else e;
    const queue = row.state orelse return;
    if (queue.status != .claimed) return;
    try setTerminal(db, arena, tenant, id, now_ms, null, try transition(queue, .fail));
}

/// Fail an uncommitted claim and publish its application outcome
/// atomically. A missing or already transitioned claim is a no-op.
pub fn failClaim(db: *Db, arena: Allocator, tenant: TenantId, id: i64, now_ms: i64) Error!void {
    return common.transact(void, db, failClaimBody, .{ db, arena, tenant, id, now_ms });
}

fn schemaExists(db: *Db, arena: Allocator, tenant: TenantId, schema: ?PayloadSchemaRef) Fault!bool {
    const s = schema orelse return true;
    return try common.countRows(db, "SELECT 1 FROM payload_schemas WHERE tenant_id = ? AND schema_id = ? " ++
        "AND version = ? AND content_hash = ?", &.{
        Db.text(try common.tenantText(arena, tenant)), Db.text(s.schema_id), Db.int(s.version), Db.text(try arena.dupe(u8, &s.content_hash)),
    }) != 0;
}

fn enqueueBody(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64, schema: ?PayloadSchemaRef, request: Request) Failure!i64 {
    const correlation = try scope(arena, tenant, request.correlation_id.toInt64());
    const existing = try common.collect(i64, arena, db, "SELECT id FROM downlink_queue WHERE tenant_id = ? AND " ++
        "correlation_id = ?", &correlation, common.int_reader);
    switch (existing.len) {
        0 => {},
        1 => return existing[0],
        else => return error.Unavailable,
    }
    const expired = if (request.expires_at_ms) |expiry| expiry <= now_ms or expiry <= 0 else false;
    if (request.fport < 1 or request.fport > 223 or expired) return error.InvalidFrame;
    if (!try schemaExists(db, arena, tenant, schema)) return error.NotFound;
    const device = Db.text(try common.euiText(arena, request.dev_eui));
    const args = [_]Data{
        correlation[0],
        correlation[1],
        device,
        Db.int(request.fport),
        common.blob(request.payload),
        Db.text(request.priority.wire()),
        Db.text(statusName(DownlinkQueue.queued)),
        common.nullableInt(request.expires_at_ms),
        Db.int(now_ms),
        if (schema) |s| Db.text(s.schema_id) else .null,
        if (schema) |s| Db.int(s.version) else .null,
        correlation[0],
        device,
    };
    return common.one(i64, try common.collect(i64, arena, db, "INSERT INTO downlink_queue (tenant_id, correlation_id, " ++
        "dev_eui, fport, payload, priority, status, expires_at_ms, " ++
        "created_at_ms, schema_id, schema_version, activation_id) " ++
        "SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, (SELECT " ++
        "s.activation_id FROM device_sessions s JOIN " ++
        "device_activations a USING (tenant_id, activation_id) " ++
        "WHERE s.tenant_id = d.tenant_id AND s.dev_eui = d.dev_eui " ++
        "AND s.active = 1 AND a.ended_at IS NULL) FROM devices d " ++
        "WHERE d.tenant_id = ? AND d.dev_eui = ? RETURNING id", &args, common.int_reader));
}

/// Return the original row ID when a correlation is replayed. Payload
/// validation against the selected EU868 data rate belongs to the caller.
pub fn enqueue(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64, request: Request) Error!i64 {
    return common.transact(i64, db, enqueueBody, .{ db, arena, tenant, now_ms, null, request });
}

/// Enqueue pre-encoded bytes with a pinned schema. For a new correlation,
/// a schema identity missing from the tenant returns `NotFound`. Replaying
/// a correlation returns the original row ID and preserves its reference.
pub fn enqueueTyped(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64, schema: PayloadSchemaRef, request: Request) Error!i64 {
    return common.transact(i64, db, enqueueBody, .{ db, arena, tenant, now_ms, @as(?PayloadSchemaRef, schema), request });
}

const optional_ref_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!?PayloadSchemaRef {
        if (rows.isNull(0)) return null;
        return try payload_refs.ofRow(arena, rows, 0);
    }
}{};

fn payloadSchemaInner(db: *Db, arena: Allocator, tenant: TenantId, id: i64) Failure!?PayloadSchemaRef {
    const args = try scope(arena, tenant, id);
    return common.one(?PayloadSchemaRef, try common.collect(?PayloadSchemaRef, arena, db, "SELECT q.schema_id, q.schema_version, s.content_hash FROM " ++
        "downlink_queue q LEFT JOIN payload_schemas s ON s.tenant_id = " ++
        "q.tenant_id AND s.schema_id = q.schema_id AND s.version = " ++
        "q.schema_version WHERE q.tenant_id = ? AND q.id = ?", &args, optional_ref_reader));
}

/// Read a queued or historical downlink's schema reference. Raw and
/// ACK-only rows return null. A missing row in the tenant is `NotFound`.
pub fn payloadSchema(db: *Db, arena: Allocator, tenant: TenantId, id: i64) Error!?PayloadSchemaRef {
    return common.protect(?PayloadSchemaRef, payloadSchemaInner(db, arena, tenant, id));
}

fn releasePiggyback(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64) Fault!void {
    try db.run("UPDATE downlink_queue AS q SET ack_required = 0, ack_expires_at_ms = " ++
        "NULL, ack_uplink_id = NULL WHERE tenant_id = ? AND status = 'queued' " ++
        "AND fport IS NOT NULL AND ack_required = 1 AND (ack_expires_at_ms <= ? " ++
        "OR NOT EXISTS (SELECT 1 FROM device_activations a WHERE a.tenant_id = " ++
        "q.tenant_id AND a.activation_id = q.activation_id AND a.ended_at IS " ++
        "NULL))", &.{ Db.text(try common.tenantText(arena, tenant)), Db.int(now_ms) });
}

const Obligation = struct { id: i64, dev_eui: []const u8, activation: i64, expiry: i64, uplink_id: i64 };

const obligation_columns = "SELECT id, dev_eui, activation_id, ack_expires_at_ms, ack_uplink_id FROM downlink_queue ";

const obligation_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Obligation {
        return .{ .id = rows.columnInt(0), .dev_eui = try arena.dupe(u8, rows.columnText(1)), .activation = rows.columnInt(2), .expiry = rows.columnInt(3), .uplink_id = rows.columnInt(4) };
    }
}{};

/// Gives the ACK that a queued application downlink would carry a row of its
/// own. Only RX1 carries ACKs, and this downlink is sent outside it.
fn separateAck(db: *Db, arena: Allocator, tenant: TenantId, id: i64, now_ms: i64) Fault!void {
    const s = try scope(arena, tenant, id);
    for (try common.collect(Obligation, arena, db, obligation_columns ++ "WHERE tenant_id = ? AND id = ? AND ack_required = 1", &s, obligation_reader)) |ack| {
        try db.run("UPDATE downlink_queue SET ack_required = 0, ack_expires_at_ms = " ++
            "NULL, ack_uplink_id = NULL WHERE tenant_id = ? AND id = ?", &s);
        try db.run("INSERT INTO downlink_queue (tenant_id, dev_eui, activation_id, " ++
            "payload, priority, status, created_at_ms, ack_required, " ++
            "ack_expires_at_ms, ack_uplink_id) VALUES (?, ?, ?, x'', 'high', " ++
            "'queued', ?, 1, ?, ?)", &.{ s[0], Db.text(ack.dev_eui), Db.int(ack.activation), Db.int(now_ms), Db.int(ack.expiry), Db.int(ack.uplink_id) });
    }
}

/// The receive window that a claim is for.
pub const Rx1 = struct {
    /// When it is sent, on the time base of the attempt plan.
    mono_ms: i64,
    /// The longest application payload its data rate can carry.
    max_payload: i64,
};

/// A ping slot that was planned and will not be used. The caller gives back
/// its airtime.
pub const Withdrawn = struct { gateway: Eui64, downlink_id: i64 };

const Slot = struct { attempt_id: i64, downlink_id: i64, gateway: Eui64, planned: bool, length: i64 };

const slot_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Slot {
        return .{
            .attempt_id = rows.columnInt(0),
            .downlink_id = rows.columnInt(1),
            .gateway = try common.checked(rows.db, Eui64.ofString(rows.columnText(2))),
            .planned = rows.columnInt(3) == 1,
            .length = rows.columnInt(4),
        };
    }
}{};

/// A ping slot after RX1 already has the lower frame counter, so the device
/// would ignore its frame once it has taken an answer in RX1.
const SlotAhead = union(enum) {
    none,
    /// Nothing may be sent in RX1.
    keep,
    /// The downlink is in the queue again, with the ACK that is due.
    withdrawn: Withdrawn,
};

fn slotAhead(db: *Db, arena: Allocator, tenant: TenantId, activation: ActivationId, now_ms: i64, rx1: Rx1, has_answers: bool) Fault!SlotAhead {
    const activation_scope = try common.sessionArgs(arena, tenant, activation);
    const slots = try common.collect(Slot, arena, db, "SELECT a.id, q.id, a.gateway_eui, a.status = 'planned', length(q.payload) " ++
        "FROM downlink_attempts a JOIN downlink_queue q ON " ++
        "q.tenant_id = a.tenant_id AND q.id = a.downlink_id WHERE a.tenant_id " ++
        "= ? AND q.activation_id = ? AND a.gps_time_us IS NOT NULL AND " ++
        "a.status IN ('planned','submitted','accepted') AND " ++
        "a.deadline_monotonic_ms - 5000 >= ?", &.{ activation_scope[0], activation_scope[1], Db.int(rx1.mono_ms) }, slot_reader);
    if (slots.len == 0) return .none;
    // The gateway has the frame, or RX1 cannot take it over.
    if (slots.len > 1 or !slots[0].planned or slots[0].length > rx1.max_payload) return .keep;
    const acks = try common.collect(Obligation, arena, db, obligation_columns ++ "WHERE tenant_id = ? AND activation_id = ? AND " ++
        "status = 'queued' AND ack_required = 1 AND ack_expires_at_ms > ? ORDER BY fport IS NOT NULL, id DESC", &.{ activation_scope[0], activation_scope[1], Db.int(now_ms) }, obligation_reader);
    if (acks.len == 0 and !has_answers) return .keep;

    const slot = slots[0];
    const s = try scope(arena, tenant, slot.downlink_id);
    try db.run("DELETE FROM downlink_attempts WHERE tenant_id = ? AND id = ?", &.{ s[0], Db.int(slot.attempt_id) });
    try db.run("UPDATE downlink_queue SET status = 'queued', frame_counter = NULL, " ++
        "claimed_at_ms = NULL WHERE tenant_id = ? AND id = ?", &s);
    if (acks.len > 0) {
        // Send the data along with the ACK. If it had to wait for another
        // slot, a device that sends often would never get it.
        const ack = acks[0];
        try db.run("DELETE FROM downlink_queue WHERE tenant_id = ? AND id = ? AND fport IS NULL", &.{ s[0], Db.int(ack.id) });
        try db.run("UPDATE downlink_queue SET ack_required = 0, ack_expires_at_ms = NULL, " ++
            "ack_uplink_id = NULL WHERE tenant_id = ? AND id = ?", &.{ s[0], Db.int(ack.id) });
        try db.run("UPDATE downlink_queue SET ack_required = 1, ack_expires_at_ms = ?, " ++
            "ack_uplink_id = ? WHERE tenant_id = ? AND id = ?", &.{ Db.int(ack.expiry), Db.int(ack.uplink_id), s[0], s[1] });
    }
    return .{ .withdrawn = .{ .gateway = slot.gateway, .downlink_id = slot.downlink_id } };
}

const claimed_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Claimed {
        return .{
            .id = rows.columnInt(0),
            .fport = common.optionalNumber(rows, 1),
            .payload = try arena.dupe(u8, rows.columnBlob(2)),
            .ack_required = rows.columnInt(3) == 1,
            .fopts = try arena.dupe(u8, rows.columnBlob(4)),
        };
    }
}{};

fn claimNextBody(db: *Db, arena: Allocator, mac_only: ?MacOnly, rx1: ?Rx1, tenant: TenantId, activation: ActivationId, now_ms: i64) Failure!?Claimed {
    const session = try common.findSession(db, arena, tenant, activation);
    try releasePiggyback(db, arena, tenant, now_ms);
    const withdrawn: ?Withdrawn = if (rx1) |window| switch (try slotAhead(db, arena, tenant, activation, now_ms, window, mac_only != null)) {
        .none => null,
        .keep => return null,
        .withdrawn => |value| value,
    } else null;
    const tenant_data = Db.text(try common.tenantText(arena, tenant));
    const candidates = try common.collect(Claimed, arena, db, "SELECT id, fport, payload, ack_required, mac_fopts FROM downlink_queue " ++
        "WHERE tenant_id = ? AND dev_eui = ? AND status = 'queued' AND " ++
        "(activation_id IS NULL OR activation_id = ?) AND " ++
        "(expires_at_ms IS NULL OR expires_at_ms > ?) AND " ++
        "(ack_expires_at_ms IS NULL OR ack_expires_at_ms > ?) ORDER BY ack_required DESC, priority = " ++
        "'high' DESC, created_at_ms, id LIMIT 1", &.{
        tenant_data,
        Db.text(try common.euiText(arena, session.candidate.dev_eui)),
        Db.int(activation.toInt64()),
        Db.int(now_ms),
        Db.int(now_ms),
    }, claimed_reader);
    switch (candidates.len) {
        0 => {
            const m = mac_only orelse return null;
            // TS001-1.0.4 §4.3.1 FOpts length.
            if (m.fopts.len == 0 or m.fopts.len > 15 or m.handoff_deadline_ms <= 0) return error.InvalidFrame;
            // The existing uplink FK links RX1-only rows to their uplink.
            // `ack_required` still controls the radio ACK.
            const id = try common.one(i64, try common.collect(i64, arena, db, "INSERT INTO downlink_queue (tenant_id, dev_eui, " ++
                "activation_id, payload, priority, status, " ++
                "created_at_ms, claimed_at_ms, " ++
                "mac_deadline_monotonic_ms, ack_uplink_id, mac_fopts) " ++
                "SELECT tenant_id, dev_eui, activation_id, x'', " ++
                "'high', 'claimed', ?, ?, ?, id, ? FROM uplink_frames " ++
                "WHERE tenant_id = ? AND activation_id = ? AND id = ? " ++
                "AND confirmed = 0 RETURNING id", &.{
                Db.int(now_ms), Db.int(now_ms),               Db.int(m.handoff_deadline_ms), common.blob(m.fopts),
                tenant_data,    Db.int(activation.toInt64()), Db.int(m.uplink_id),
            }, common.int_reader));
            return Claimed{ .id = id, .fport = null, .payload = "", .ack_required = false, .fopts = m.fopts };
        },
        1 => {
            var claimed = candidates[0];
            claimed.withdrawn = withdrawn;
            const state = try transition(DownlinkQueue.queued, .claim);
            try db.run("UPDATE downlink_queue SET status = ?, activation_id = ?, " ++
                "claimed_at_ms = ? WHERE tenant_id = ? AND id = ?", &.{
                Db.text(statusName(state)), Db.int(activation.toInt64()), Db.int(now_ms), tenant_data, Db.int(claimed.id),
            });
            return claimed;
        },
        else => return error.Unavailable,
    }
}

/// Bind the next eligible row to the active session. An ACK-only row has
/// no application correlation ID or FPort. When no pending row is eligible,
/// `mac_only` creates a claimed RX1-only row linked to the accepted
/// unconfirmed uplink. For `rx1`, a ping slot planned after it is withdrawn
/// when there is something to answer; otherwise, or when the gateway already
/// has that frame, the result is null.
pub fn claimNext(db: *Db, arena: Allocator, mac_only: ?MacOnly, rx1: ?Rx1, tenant: TenantId, activation: ActivationId, now_ms: i64) Error!?Claimed {
    return common.transact(?Claimed, db, claimNextBody, .{ db, arena, mac_only, rx1, tenant, activation, now_ms });
}

fn releaseClaimBody(db: *Db, arena: Allocator, tenant: TenantId, id: i64) Failure!void {
    const s = try scope(arena, tenant, id);
    try db.run("DELETE FROM downlink_queue WHERE tenant_id = ? AND id = ? AND " ++
        "status = 'claimed' AND mac_deadline_monotonic_ms IS NOT NULL", &s);
    try db.run("UPDATE downlink_queue SET status = 'queued', claimed_at_ms = " ++
        "NULL WHERE tenant_id = ? AND id = ? AND status = 'claimed'", &s);
}

/// Return an uncommitted RX1 claim to the queue after a reservation
/// conflict. Discard a synthetic MAC-answer-only row tied to this window.
pub fn releaseClaim(db: *Db, arena: Allocator, tenant: TenantId, id: i64) Error!void {
    return common.transact(void, db, releaseClaimBody, .{ db, arena, tenant, id });
}

fn due(now: i64, deadline: ?i64) bool {
    return if (deadline) |d| d <= now else false;
}

const CommitArgs = struct {
    tenant: TenantId,
    id: i64,
    activation: uplink_tx.ActivationRef,
    counter: i64,
    phy_payload: []const u8,
    gateway: Eui64,
    timing: AttemptTiming,
    frequency_hz: i64,
    data_rate: DataRate,
    coding_rate: []const u8,
    power_dbm: i64,
    handoff_deadline_ms: i64,
    outcome_deadline_ms: i64,
    now_ms: i64,
    now_mono_ms: i64,
};

/// Whether a frame planned for RX1 is still to be sent. It has the lower
/// frame counter, so an immediate frame must not overtake it.
fn answerAhead(db: *Db, arena: Allocator, c: CommitArgs) Fault!bool {
    const activation_scope = try common.sessionArgs(arena, c.tenant, c.activation.id);
    return try common.countRows(db, "SELECT 1 FROM downlink_attempts a JOIN downlink_queue q ON " ++
        "q.tenant_id = a.tenant_id AND q.id = a.downlink_id WHERE a.tenant_id " ++
        "= ? AND q.activation_id = ? AND a.rx_window = 1 AND " ++
        "a.status IN ('planned','submitted','accepted') AND " ++
        "a.deadline_monotonic_ms > ? LIMIT 1", &.{ activation_scope[0], activation_scope[1], Db.int(c.now_mono_ms +| 5_000) }) != 0;
}

fn commitBody(db: *Db, arena: Allocator, c: CommitArgs) Failure!Committed {
    const row = try stateAndActivation(db, arena, c.tenant, c.id);
    const activation_id = c.activation.id.toInt64();
    const s = try scope(arena, c.tenant, c.id);
    var state: ?DownlinkQueue = row.state;
    switch (c.timing) {
        .gps, .immediate => {
            const ok = if (row.state) |q| q.status == .queued and row.fport != null else false;
            if (!ok) return error.InvalidTransition;
            const is_immediate = Db.int(@intFromBool(c.timing == .immediate));
            switch (try common.countRows(db, "SELECT 1 FROM downlink_queue q JOIN " ++
                "device_activations d ON d.tenant_id = q.tenant_id AND " ++
                "d.dev_eui = q.dev_eui WHERE q.tenant_id = ? AND q.id " ++
                "= ? AND d.activation_id = ? AND NOT EXISTS (SELECT 1 " ++
                "FROM downlink_attempts a JOIN downlink_queue pending " ++
                "ON pending.tenant_id = a.tenant_id AND pending.id = " ++
                "a.downlink_id WHERE a.tenant_id = q.tenant_id AND " ++
                "pending.dev_eui = q.dev_eui AND ((? = 0 AND " ++
                "a.gps_time_us IS NOT NULL) OR (? = 1 AND a.immediate " ++
                "IS 1)) AND a.status IN ('planned','submitted'))", &.{ s[0], s[1], Db.int(activation_id), is_immediate, is_immediate })) {
                0 => return error.NotFound,
                1 => {},
                else => return error.Unavailable,
            }
            if (c.timing == .immediate and try answerAhead(db, arena, c)) return error.InvalidTransition;
            try separateAck(db, arena, c.tenant, c.id, c.now_ms);
            state = try transition(row.state.?, .claim);
        },
        .rx1 => {},
    }
    const wrong_binding = if (row.activation) |bound| bound != activation_id else false;
    const unbound_rx1 = c.timing == .rx1 and row.activation == null;
    if (wrong_binding or unbound_rx1) return error.StaleActivation;
    if (due(c.now_ms, row.expiry) or (c.timing == .rx1 and due(c.now_ms, row.ack_expiry)) or c.now_mono_ms >= c.handoff_deadline_ms)
        return error.DeadlinePassed;
    const scheduled = try transition(state orelse return error.InvalidTransition, .{ .schedule = c.counter });
    const activation_scope = try common.sessionArgs(arena, c.tenant, c.activation.id);
    const sessions = try common.collect(common.Session, arena, db, common.session_columns ++ common.session_source ++ common.session_scope, &activation_scope, common.session_reader);
    const session = switch (sessions.len) {
        0 => return error.StaleActivation,
        1 => if (sessions[0].version.eql(c.activation.expected_version)) sessions[0] else return error.StaleActivation,
        else => return error.Unavailable,
    };
    if (c.counter != try session.nextDownlinkCounter()) return error.StaleActivation;
    const column = if (row.fport == null) "n_fcnt_down" else "a_fcnt_down";
    const version = try common.checked(db, Revision.ofInt64(session.version.toInt64() +% 1));
    const gateway = Db.text(try common.euiText(arena, c.gateway));
    switch (try common.countRows(db, "SELECT 1 FROM gateways WHERE tenant_id = ? AND " ++
        "gateway_eui = ? AND enabled = 1 AND (? = 0 OR " ++
        "class_b_downlink = 1)", &.{ s[0], gateway, Db.int(@intFromBool(c.timing == .gps)) })) {
        0 => return error.NotFound,
        1 => {},
        else => return error.Unavailable,
    }
    const counter_sql = try std.mem.concat(arena, u8, &.{ "UPDATE device_sessions SET ", column, " = ?, updated_at = CURRENT_TIMESTAMP WHERE tenant_id = ? " ++
        "AND activation_id = ?" });
    try db.run(counter_sql, &.{ Db.int(c.counter), activation_scope[0], activation_scope[1] });
    try db.run("UPDATE device_activations SET version = ? WHERE tenant_id " ++
        "= ? AND activation_id = ?", &.{ Db.int(version.toInt64()), activation_scope[0], activation_scope[1] });
    try db.run("UPDATE downlink_queue SET status = ?, frame_counter = ?, " ++
        "activation_id = ?, claimed_at_ms = " ++
        "COALESCE(claimed_at_ms, ?) WHERE tenant_id = ? AND id = ?", &.{
        Db.text(statusName(scheduled)), Db.int(c.counter), Db.int(activation_id), Db.int(c.now_ms), s[0], s[1],
    });
    var rx_window: Data = .null;
    var tmst: Data = .null;
    var xtime: Data = .null;
    var rctx: Data = .null;
    var delay: Data = .null;
    var gps: Data = .null;
    var immediate: Data = .null;
    switch (c.timing) {
        .gps => |t| gps = Db.int(t.toUs()),
        .immediate => immediate = Db.int(1),
        .rx1 => |t| switch (t) {
            .tmst => |v| {
                rx_window = Db.int(1);
                tmst = Db.int(v);
            },
            .xtime => |x| {
                rx_window = Db.int(1);
                xtime = Db.int(x.xtime);
                rctx = Db.int(x.rctx);
                delay = Db.int(x.rx_delay_s);
            },
        },
    }
    try db.run("INSERT INTO downlink_attempts (tenant_id, downlink_id, " ++
        "gateway_eui, attempt, rx_window, concentrator_tmst, " ++
        "station_xtime, station_rctx, rx_delay_s, gps_time_us, " ++
        "immediate, frequency_hz, data_rate, coding_rate, " ++
        "power_dbm, handoff_deadline_monotonic_ms, " ++
        "deadline_monotonic_ms, phy_payload, status, " ++
        "created_at_ms) VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, " ++
        "?, ?, ?, ?, ?, ?, ?, 'planned', ?)", &.{
        s[0],                          s[1],
        gateway,                       rx_window,
        tmst,                          xtime,
        rctx,                          delay,
        gps,                           immediate,
        Db.int(c.frequency_hz),        Db.text(try common.dataRateText(arena, c.data_rate)),
        Db.text(c.coding_rate),        Db.int(c.power_dbm),
        Db.int(c.handoff_deadline_ms), Db.int(c.outcome_deadline_ms),
        common.blob(c.phy_payload),    Db.int(c.now_ms),
    });
    return .{ .attempt_id = db.lastInsertRowid(), .version = version };
}

fn commit(db: *Db, arena: Allocator, c: CommitArgs) Error!Committed {
    if (c.phy_payload.len == 0 or c.power_dbm > 16 or c.coding_rate.len == 0 or
        c.handoff_deadline_ms <= 0 or c.outcome_deadline_ms <= c.handoff_deadline_ms)
        return error.InvalidFrame;
    return common.transact(Committed, db, commitBody, .{ db, arena, c });
}

/// Commit the immutable RX1 plan and PHY bytes with the next counter and
/// activation revision. The counter is that of `Session.nextDownlinkCounter`,
/// stored for frames with or without application data. Station plans retain the original
/// radio context and RX1 delay.
pub fn commitAttempt(db: *Db, arena: Allocator, tenant: TenantId, id: i64, activation: uplink_tx.ActivationRef, counter: i64, phy_payload: []const u8, plan: Plan, now_ms: i64, now_mono_ms: i64) Error!Committed {
    return commit(db, arena, .{
        .tenant = tenant,
        .id = id,
        .activation = activation,
        .counter = counter,
        .phy_payload = phy_payload,
        .gateway = plan.gateway,
        .timing = .{ .rx1 = plan.radio.timing },
        .frequency_hz = plan.radio.frequency_hz,
        .data_rate = plan.radio.data_rate,
        .coding_rate = plan.coding_rate,
        .power_dbm = plan.power_dbm,
        .handoff_deadline_ms = plan.handoff_deadline_ms,
        .outcome_deadline_ms = plan.outcome_deadline_ms,
        .now_ms = now_ms,
        .now_mono_ms = now_mono_ms,
    });
}

/// The radio settings of a GPS or immediate attempt.
pub const Radio = struct {
    gateway: Eui64,
    frequency_hz: i64,
    data_rate: DataRate,
    coding_rate: []const u8,
    power_dbm: i64,
    handoff_deadline_ms: i64,
    outcome_deadline_ms: i64,
};

fn commitWith(db: *Db, arena: Allocator, tenant: TenantId, id: i64, activation: uplink_tx.ActivationRef, counter: i64, phy_payload: []const u8, timing: AttemptTiming, radio: Radio, now_ms: i64, now_mono_ms: i64) Error!Committed {
    return commit(db, arena, .{
        .tenant = tenant,
        .id = id,
        .activation = activation,
        .counter = counter,
        .phy_payload = phy_payload,
        .gateway = radio.gateway,
        .timing = timing,
        .frequency_hz = radio.frequency_hz,
        .data_rate = radio.data_rate,
        .coding_rate = radio.coding_rate,
        .power_dbm = radio.power_dbm,
        .handoff_deadline_ms = radio.handoff_deadline_ms,
        .outcome_deadline_ms = radio.outcome_deadline_ms,
        .now_ms = now_ms,
        .now_mono_ms = now_mono_ms,
    });
}

/// Claim a queued application downlink and commit a GPS attempt
/// atomically, provided the device has no unfinished GPS attempt.
pub fn commitGps(db: *Db, arena: Allocator, tenant: TenantId, id: i64, activation: uplink_tx.ActivationRef, counter: i64, phy_payload: []const u8, gps: GpsTime, radio: Radio, now_ms: i64, now_mono_ms: i64) Error!Committed {
    return commitWith(db, arena, tenant, id, activation, counter, phy_payload, .{ .gps = gps }, radio, now_ms, now_mono_ms);
}

/// Claim a queued application downlink and commit an immediate attempt
/// atomically, provided the device has no unfinished immediate attempt.
pub fn commitImmediate(db: *Db, arena: Allocator, tenant: TenantId, id: i64, activation: uplink_tx.ActivationRef, counter: i64, phy_payload: []const u8, radio: Radio, now_ms: i64, now_mono_ms: i64) Error!Committed {
    return commitWith(db, arena, tenant, id, activation, counter, phy_payload, .immediate, radio, now_ms, now_mono_ms);
}

const attempt_source = " FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id = " ++
    "a.tenant_id AND q.id = a.downlink_id WHERE a.tenant_id = ?";

const attempt_columns = "SELECT a.id, q.id, a.status, q.status, q.frame_counter, q.expires_at_ms, " ++
    "q.ack_expires_at_ms, a.handoff_deadline_monotonic_ms, " ++
    "a.deadline_monotonic_ms, a.concentrator_tmst, a.station_xtime, " ++
    "a.station_rctx, a.rx_delay_s, a.gps_time_us, a.immediate";

const Pending = struct {
    attempt_id: i64,
    downlink_id: i64,
    attempt: ?Attempt.State,
    queue: ?DownlinkQueue,
    expiry: ?i64,
    ack_expiry: ?i64,
    handoff_deadline: i64,
    outcome_deadline: i64,
    timing: AttemptTiming,
};

const pending_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Pending {
        const db = rows.db;
        const status = rows.columnText(2);
        const eq = std.mem.eql;
        const attempt: ?Attempt.State = if (eq(u8, status, "planned"))
            .planned
        else if (eq(u8, status, "submitted"))
            .submitted
        else if (eq(u8, status, "accepted") or eq(u8, status, "rejected") or eq(u8, status, "timeout"))
            null
        else
            return common.storageFail(db, "invalid persisted attempt state");
        var cols: [6]Data = undefined;
        for (&cols, 9..) |*v, i| v.* = rows.columnData(i);
        const isNull = struct {
            fn f(d: Data) bool {
                return d == .null;
            }
        }.f;
        const timing: AttemptTiming = blk: {
            if (cols[0] == .int and isNull(cols[1]) and isNull(cols[2]) and isNull(cols[3]) and isNull(cols[4]) and isNull(cols[5]))
                break :blk .{ .rx1 = .{ .tmst = cols[0].int } };
            if (isNull(cols[0]) and cols[1] == .int and cols[2] == .int and cols[3] == .int and isNull(cols[4]) and isNull(cols[5]))
                break :blk .{ .rx1 = .{ .xtime = .{ .xtime = cols[1].int, .rctx = cols[2].int, .rx_delay_s = cols[3].int } } };
            if (isNull(cols[0]) and isNull(cols[1]) and isNull(cols[2]) and isNull(cols[3]) and cols[4] == .int and isNull(cols[5]))
                break :blk .{ .gps = GpsTime.ofUs(cols[4].int) orelse return common.storageFail(db, "invalid persisted GPS time") };
            if (isNull(cols[0]) and isNull(cols[1]) and isNull(cols[2]) and isNull(cols[3]) and isNull(cols[4]) and cols[5] == .int and cols[5].int == 1)
                break :blk .immediate;
            return common.storageFail(db, "invalid persisted attempt timing");
        };
        return .{
            .timing = timing,
            .attempt_id = rows.columnInt(0),
            .downlink_id = rows.columnInt(1),
            .attempt = attempt,
            .queue = try restore(db, rows.columnText(3), common.optionalNumber(rows, 4)),
            .expiry = common.optionalNumber(rows, 5),
            .ack_expiry = common.optionalNumber(rows, 6),
            .handoff_deadline = rows.columnInt(7),
            .outcome_deadline = rows.columnInt(8),
        };
    }
}{};

fn findAttempt(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64) Failure!Pending {
    const args = try scope(arena, tenant, attempt_id);
    return common.one(Pending, try common.collect(Pending, arena, db, attempt_columns ++ attempt_source ++ " AND a.id = ?", &args, pending_reader));
}

fn planTimingInner(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64) Failure!AttemptTiming {
    return (try findAttempt(db, arena, tenant, attempt_id)).timing;
}

/// Reload any attempt's timing by tenant and attempt ID, including during
/// recovery. `NotFound` if the attempt does not exist in that tenant.
pub fn loadAttemptPlanTiming(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64) Error!AttemptTiming {
    return common.protect(AttemptTiming, planTimingInner(db, arena, tenant, attempt_id));
}

/// Reload an RX1 attempt's radio timing. GPS or immediate attempts return
/// `InvalidTransition`; a missing attempt `NotFound`.
pub fn loadAttemptTiming(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64) Error!Rx1Plan.Timing {
    return switch (try loadAttemptPlanTiming(db, arena, tenant, attempt_id)) {
        .rx1 => |radio| radio,
        .gps, .immediate => error.InvalidTransition,
    };
}

fn recordHandoffBody(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64, now_mono_ms: i64) Failure!void {
    const pending = try findAttempt(db, arena, tenant, attempt_id);
    const attempt = pending.attempt orelse return error.InvalidTransition;
    const queue = pending.queue orelse return error.InvalidTransition;
    _ = Attempt.transition(attempt, .submit) catch return error.InvalidTransition;
    const state = try transition(queue, .send);
    if (now_mono_ms >= pending.handoff_deadline or due(now_ms, pending.expiry) or due(now_ms, pending.ack_expiry))
        return error.DeadlinePassed;
    const s = try scope(arena, tenant, attempt_id);
    try db.run("UPDATE downlink_attempts SET status = 'submitted' " ++
        "WHERE tenant_id = ? AND id = ?", &s);
    try setStatus(db, arena, tenant, pending.downlink_id, state);
}

/// Mark a planned attempt as submitted and its queue row as sent.
pub fn recordHandoff(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64, now_mono_ms: i64) Error!void {
    return common.transact(void, db, recordHandoffBody, .{ db, arena, tenant, attempt_id, now_ms, now_mono_ms });
}

fn rejectionCode(rejection: Attempt.Rejection) []const u8 {
    return switch (rejection) {
        .too_late => "TOO_LATE",
        .too_early => "TOO_EARLY",
        .collision_packet => "COLLISION_PACKET",
        .collision_beacon => "COLLISION_BEACON",
        .tx_freq => "TX_FREQ",
        .tx_power => "TX_POWER",
        .gps_unlocked => "GPS_UNLOCKED",
        .unknown => |code| code,
    };
}

fn applyOutcome(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64, pending: Pending, outcome: Attempt.Outcome) Failure!bool {
    const attempt = pending.attempt orelse return false;
    const queue = pending.queue orelse return false;
    _ = Attempt.transition(attempt, .{ .complete = outcome }) catch return false;
    const status: []const u8, const code: ?[]const u8, const event: DownlinkQueue.Event = switch (outcome) {
        .accepted => .{ "accepted", "NONE", .acknowledge },
        .rejected => |r| .{ "rejected", rejectionCode(r), .fail },
        .timeout => .{ "timeout", null, .fail },
    };
    const state = try transition(queue, event);
    const s = try scope(arena, tenant, pending.attempt_id);
    try db.run("UPDATE downlink_attempts SET status = ?, tx_ack_code = ?, " ++
        "completed_at_ms = ? WHERE tenant_id = ? AND id = ?", &.{ Db.text(status), Db.optText(code), Db.int(now_ms), s[0], s[1] });
    try setTerminal(db, arena, tenant, pending.downlink_id, now_ms, code, state);
    return true;
}

fn recordOutcomeBody(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64, now_mono_ms: i64, outcome: Attempt.Outcome) Failure!bool {
    const pending = findAttempt(db, arena, tenant, attempt_id) catch |e| return if (e == error.NotFound) false else e;
    const elapsed = now_mono_ms >= pending.outcome_deadline;
    const timely = switch (outcome) {
        .timeout => elapsed,
        .accepted, .rejected => !elapsed,
    };
    if (!timely) return false;
    return applyOutcome(db, arena, tenant, now_ms, pending, outcome);
}

/// Apply one outcome for the attempt identified by the transport. Return
/// false for unknown attempts, duplicates, premature timeouts or gateway
/// outcomes at or after the outcome deadline. The application outcome
/// event is written with the terminal state.
pub fn recordOutcome(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64, now_mono_ms: i64, outcome: Attempt.Outcome) Error!bool {
    return common.transact(bool, db, recordOutcomeBody, .{ db, arena, tenant, attempt_id, now_ms, now_mono_ms, outcome });
}

/// Apply a Basic Station confirmation, whose transport identifies attempts
/// by `(gateway, diid)` rather than by tenant. The durable attempt ID is
/// unique in the Store; the gateway check prevents a different router from
/// completing it.
pub const GatewayAttempt = struct { tenant: TenantId, downlink_id: i64, dev_eui: Eui64 };

pub fn recordOutcomeFromGateway(db: *Db, arena: Allocator, gateway: Eui64, attempt_id: i64, now_ms: i64, now_mono_ms: i64, outcome: Attempt.Outcome) Error!?GatewayAttempt {
    var rows = db.query("SELECT a.tenant_id, a.downlink_id, q.dev_eui FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id = a.tenant_id AND q.id = a.downlink_id WHERE a.id = ? AND a.gateway_eui = ? LIMIT 1", &.{ Db.int(attempt_id), Db.text(&gateway.toString()) }) catch return error.Unavailable;
    defer rows.deinit();
    if (!(rows.next() catch return error.Unavailable)) return null;
    const tenant = TenantId.ofString(rows.columnText(0)) catch return error.Unavailable;
    const downlink_id = rows.columnInt(1);
    const dev_eui = Eui64.ofString(rows.columnText(2)) catch return error.Unavailable;
    _ = try recordOutcome(db, arena, tenant, attempt_id, now_ms, now_mono_ms, outcome);
    return .{ .tenant = tenant, .downlink_id = downlink_id, .dev_eui = dev_eui };
}

/// The device an attempt was for.
pub fn attemptDevice(db: *Db, tenant: TenantId, attempt_id: i64) Error!Eui64 {
    var rows = db.query("SELECT q.dev_eui FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id = a.tenant_id AND q.id = a.downlink_id WHERE a.tenant_id = ? AND a.id = ?", &.{ Db.text(tenant.toString()), Db.int(attempt_id) }) catch return error.Unavailable;
    defer rows.deinit();
    if (!(rows.next() catch return error.Unavailable)) return error.NotFound;
    return Eui64.ofString(rows.columnText(0)) catch error.Unavailable;
}

fn missHandoffBody(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64, kind: std.meta.Tag(AttemptTiming)) Failure!bool {
    const pending = try findAttempt(db, arena, tenant, attempt_id);
    const attempt = pending.attempt orelse return false;
    const queue = pending.queue orelse return false;
    if (attempt != .planned or pending.timing != kind) return false;
    const state = try transition(queue, .fail);
    const s = try scope(arena, tenant, attempt_id);
    try db.run("UPDATE downlink_attempts SET status = 'rejected', " ++
        "tx_ack_code = 'TOO_LATE', completed_at_ms = ? WHERE " ++
        "tenant_id = ? AND id = ?", &.{ Db.int(now_ms), s[0], s[1] });
    try setTerminal(db, arena, tenant, pending.downlink_id, now_ms, null, state);
    return true;
}

/// Finish a GPS attempt whose handoff window was missed.
pub fn missGps(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64) Error!bool {
    return common.transact(bool, db, missHandoffBody, .{ db, arena, tenant, attempt_id, now_ms, .gps });
}

/// Finish a planned RX1 attempt whose gateway handoff failed.
pub fn missRx1(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64) Error!bool {
    return common.transact(bool, db, missHandoffBody, .{ db, arena, tenant, attempt_id, now_ms, .rx1 });
}

/// Finish a planned immediate attempt after a missed handoff or on
/// recovery, writing its application outcome event with the terminal state.
pub fn missImmediate(db: *Db, arena: Allocator, tenant: TenantId, attempt_id: i64, now_ms: i64) Error!bool {
    return common.transact(bool, db, missHandoffBody, .{ db, arena, tenant, attempt_id, now_ms, .immediate });
}

const Expired = struct { id: i64, queue: ?DownlinkQueue };

const expired_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Expired {
        return .{ .id = rows.columnInt(0), .queue = try restore(rows.db, rows.columnText(1), common.optionalNumber(rows, 2)) };
    }
}{};

fn expireDueBody(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64, now_mono_ms: i64) Failure!i64 {
    try releasePiggyback(db, arena, tenant, now_ms);
    const tenant_data = Db.text(try common.tenantText(arena, tenant));
    const timed_out = try common.collect(Pending, arena, db, attempt_columns ++ attempt_source ++
        " AND a.status = 'submitted' AND a.deadline_monotonic_ms <= ?", &.{ tenant_data, Db.int(now_mono_ms) }, pending_reader);
    var count: i64 = 0;
    for (timed_out) |pending| {
        const applied = applyOutcome(db, arena, tenant, now_ms, pending, .timeout) catch return error.Unavailable;
        if (applied) count += 1;
    }
    const expired = try common.collect(Expired, arena, db, "SELECT q.id, q.status, q.frame_counter FROM (" ++
        "SELECT id FROM downlink_queue WHERE tenant_id = ? AND status IN " ++
        "('queued','claimed','scheduled') AND expires_at_ms <= ? UNION " ++
        "SELECT id FROM downlink_queue WHERE tenant_id = ? AND status IN " ++
        "('queued','claimed','scheduled') AND ack_expires_at_ms <= ? UNION " ++
        "SELECT id FROM downlink_queue WHERE tenant_id = ? AND status IN " ++
        "('queued','claimed','scheduled') AND mac_deadline_monotonic_ms <= ? UNION " ++
        "SELECT a.downlink_id FROM downlink_attempts a JOIN downlink_queue d " ++
        "ON d.tenant_id = a.tenant_id AND d.id = a.downlink_id WHERE " ++
        "a.tenant_id = ? AND a.status = 'planned' AND " ++
        "a.handoff_deadline_monotonic_ms <= ? AND d.status = 'scheduled') due " ++
        "JOIN downlink_queue q ON q.id = due.id WHERE q.tenant_id = ?", &.{
        tenant_data, Db.int(now_ms),
        tenant_data, Db.int(now_ms),
        tenant_data, Db.int(now_mono_ms),
        tenant_data, Db.int(now_mono_ms),
        tenant_data,
    }, expired_reader);
    for (expired) |e| {
        const queue = e.queue orelse return common.storageFail(db, "expected active downlink");
        const s = try scope(arena, tenant, e.id);
        const missed = try common.countRows(db, "SELECT 1 FROM downlink_attempts WHERE tenant_id = ? " ++
            "AND downlink_id = ? AND status = 'planned'", &s) != 0;
        if (missed) try db.run("UPDATE downlink_attempts SET status = 'rejected', " ++
            "tx_ack_code = 'TOO_LATE', completed_at_ms = ? WHERE " ++
            "tenant_id = ? AND downlink_id = ? AND status = 'planned'", &.{ Db.int(now_ms), s[0], s[1] });
        try setTerminal(db, arena, tenant, e.id, now_ms, null, try advance(db, queue, if (missed) .fail else .expire));
    }
    return count + @as(i64, @intCast(expired.len));
}

/// Expire eligible queue rows and time out submitted attempts, returning
/// the number of terminal transitions. `now_ms` and queue deadlines are
/// Unix milliseconds; `now_mono_ms` and plan deadlines share one monotonic
/// clock.
pub fn expireDue(db: *Db, arena: Allocator, tenant: TenantId, now_ms: i64, now_mono_ms: i64) Error!i64 {
    return common.transact(i64, db, expireDueBody, .{ db, arena, tenant, now_ms, now_mono_ms });
}
