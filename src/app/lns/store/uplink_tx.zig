//! OCaml `Lns_store.Uplink_tx`: persisting a fresh, authenticated frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const payload_refs = @import("payload_refs.zig");
const Db = common.Db;
const Data = common.Data;
const Result = common.Result;
const Error = common.Error;
const Fault = common.Fault;
const domain = common.domain;
const yojson = common.yojson;
const TenantId = domain.TenantId;
const ActivationId = domain.ActivationId;
const CorrelationId = domain.CorrelationId;
const Revision = domain.Revision;
const Eui64 = domain.Eui64;
const DevAddr = domain.DevAddr;
const PayloadSchemaRef = domain.PayloadSchemaRef;
const gateway_core = @import("../../../lib/lorawan/gateway_core.zig");
const Uplink = gateway_core.Uplink;

pub const ActivationRef = struct { id: ActivationId, expected_version: Revision };
pub const ClassB = struct { bit: bool, periodicity: ?i64 };
pub const Acknowledgment = union(enum) {
    unconfirmed,
    confirmed: struct { expires_at_ms: i64 },
};

pub const ApplicationPayload = struct { port: i64, payload: []const u8 };

pub const Frame = struct {
    correlation_id: CorrelationId,
    fcnt_up: i64,
    fingerprint: []const u8,
    phy_payload: []const u8,
    application_payload: ?ApplicationPayload,
    acknowledgment: Acknowledgment,
    received_at: []const u8,
};

pub const Accepted = struct {
    uplink_id: i64,
    version: Revision,
    application_sequence: ?i64,
    unexpected_class_b_bit: bool,
};

fn finite(value: ?f64) ?f64 {
    const v = value orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

fn floatData(value: ?f64) Data {
    return if (finite(value)) |v| .{ .float = v } else .null;
}

fn gatewayEui(arena: Allocator, rx: Uplink) Allocator.Error![]const u8 {
    return common.euiText(arena, .{ .bits = rx.gateway });
}

fn insertReception(db: *Db, arena: Allocator, tenant_id: []const u8, uplink_id: i64, received_at: []const u8, rx: Uplink) Fault!void {
    var tmst: ?i64 = null;
    var chain: ?i64 = null;
    var xtime: ?i64 = null;
    var rctx: ?i64 = null;
    if (rx.counter) |counter| switch (counter) {
        .tmst => |t| {
            tmst = t.counter_us;
            chain = t.rx_rf_chain;
        },
        .xtime => |x| {
            xtime = x.xtime;
            rctx = x.rctx;
        },
    };
    try db.run("INSERT INTO uplink_receptions (tenant_id, uplink_id, gateway_eui, " ++
        "concentrator_tmst, rx_rf_chain, station_xtime, station_rctx, " ++
        "gps_time_us, frequency_hz, data_rate, rssi, snr, received_at) VALUES " ++
        "(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", &.{
        Db.text(tenant_id),
        Db.int(uplink_id),
        Db.text(try gatewayEui(arena, rx)),
        common.nullableInt(tmst),
        common.nullableInt(chain),
        common.nullableInt(xtime),
        common.nullableInt(rctx),
        common.nullableInt(rx.gps_time_us),
        Db.int(rx.frequency_hz),
        Db.text(try common.dataRateText(arena, rx.data_rate)),
        floatData(rx.rssi_dbm),
        floatData(rx.snr_db),
        Db.text(received_at),
    });
}

fn metric(value: ?f64) yojson.Value {
    return if (finite(value)) |v| .{ .float = v } else .null;
}

fn receptionJson(arena: Allocator, rx: Uplink) Allocator.Error!yojson.Value {
    const members = try arena.dupe(yojson.Value.Member, &.{
        .{ .key = "gateway_eui", .value = .{ .string = try gatewayEui(arena, rx) } },
        .{ .key = "frequency_hz", .value = .{ .int = rx.frequency_hz } },
        .{ .key = "data_rate", .value = .{ .string = try common.dataRateText(arena, rx.data_rate) } },
        .{ .key = "rssi", .value = metric(rx.rssi_dbm) },
        .{ .key = "snr", .value = metric(rx.snr_db) },
    });
    return .{ .assoc = members };
}

const ref_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!PayloadSchemaRef {
        return payload_refs.ofRow(arena, rows, 0);
    }
}{};

fn resolveSchema(db: *Db, arena: Allocator, tenant_id: []const u8, uplink_id: i64, dev_eui: Eui64, port: i64) Fault!?PayloadSchemaRef {
    const found = try common.collect(PayloadSchemaRef, arena, db, payload_refs.resolve_uplink_sql, &.{
        Db.text(tenant_id), Db.int(uplink_id), Db.text(try common.euiText(arena, dev_eui)), Db.int(port),
    }, ref_reader);
    return switch (found.len) {
        0 => null,
        1 => found[0],
        else => common.storageFail(db, "duplicate uplink payload binding"),
    };
}

fn writeEvent(db: *Db, arena: Allocator, tenant_id: []const u8, app_id: []const u8, candidate: domain.Resolution.Candidate, uplink_id: i64, frame: Frame, receptions: []const Uplink, port: i64, payload: []const u8, schema: ?PayloadSchemaRef) Fault!i64 {
    const event_id = try common.decimal(arena, uplink_id);
    const correlation_id = frame.correlation_id.toInt64();
    const dev_eui = try common.euiText(arena, candidate.dev_eui);
    const event_type = "application.uplink";
    const b64 = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, b64.calcSize(payload.len));
    _ = b64.encode(encoded, payload);
    const reception_list = try arena.alloc(yojson.Value, receptions.len);
    for (reception_list, receptions) |*out, rx| out.* = try receptionJson(arena, rx);
    var members: std.ArrayList(yojson.Value.Member) = .empty;
    try members.appendSlice(arena, &.{
        .{ .key = "version", .value = .{ .int = 1 } },
        .{ .key = "type", .value = .{ .string = event_type } },
        .{ .key = "event_id", .value = .{ .string = event_id } },
        .{ .key = "correlation_id", .value = .{ .string = try common.decimal(arena, correlation_id) } },
        .{ .key = "tenant_id", .value = .{ .string = tenant_id } },
        .{ .key = "application_id", .value = .{ .string = app_id } },
        .{ .key = "device_id", .value = .{ .string = dev_eui } },
        .{ .key = "dev_eui", .value = .{ .string = dev_eui } },
        .{ .key = "activation_id", .value = .{ .string = try common.decimal(arena, candidate.activation_id.toInt64()) } },
        .{ .key = "dev_addr", .value = .{ .string = try common.devAddrText(arena, candidate.dev_addr) } },
        .{ .key = "fcnt_up", .value = .{ .intlit = try common.decimal(arena, frame.fcnt_up) } },
        .{ .key = "fport", .value = .{ .int = port } },
        .{ .key = "payload_base64", .value = .{ .string = encoded } },
        .{ .key = "received_at", .value = .{ .string = frame.received_at } },
        .{ .key = "best_reception", .value = if (reception_list.len == 0) .null else reception_list[0] },
        .{ .key = "receptions", .value = .{ .list = reception_list } },
    });
    if (schema) |s| {
        const fields = try arena.dupe(yojson.Value.Member, &.{
            .{ .key = "schema_id", .value = .{ .string = s.schema_id } },
            .{ .key = "version", .value = .{ .int = s.version } },
            .{ .key = "content_hash", .value = .{ .string = try arena.dupe(u8, &s.content_hash) } },
        });
        try members.append(arena, .{ .key = "payload_schema", .value = .{ .assoc = fields } });
    }
    const payload_json = try common.jsonString(db, arena, .{ .assoc = members.items });
    return common.insertApplicationEvent(db, arena, null, tenant_id, app_id, correlation_id, event_type, payload_json);
}

fn validFrame(frame: Frame, receptions: []const Uplink) bool {
    const valid_ack = switch (frame.acknowledgment) {
        .unconfirmed => true,
        .confirmed => |c| c.expires_at_ms > 0,
    };
    const valid_port = if (frame.application_payload) |a| a.port >= 1 and a.port <= 223 else true;
    if (!(valid_ack and valid_port and frame.fcnt_up >= 0 and frame.fcnt_up <= 0xffff_ffff and
        frame.fingerprint.len == 32 and frame.phy_payload.len > 0 and receptions.len > 0 and
        receptions.len <= domain.Dedup.max_observations)) return false;
    for (receptions) |rx| if (!std.mem.eql(u8, rx.phy_payload, frame.phy_payload)) return false;
    return true;
}

const OptInt = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!?i64 {
        return switch (rows.columnData(0)) {
            .int => |ms| ms,
            else => null,
        };
    }
};

fn updateClassB(db: *Db, arena: Allocator, tenant: TenantId, activation: ActivationId, dev_eui: Eui64, received_at: []const u8, class_b: ?ClassB) Fault!Result(bool, Error) {
    const update = class_b orelse return .{ .ok = false };
    const profiles = try common.collect([]const u8, arena, db, "SELECT p.device_class FROM devices d JOIN device_profiles p ON " ++
        "p.tenant_id = d.tenant_id AND p.id = d.device_profile_id WHERE " ++
        "d.tenant_id = ? AND d.dev_eui = ?", &.{
        Db.text(try common.tenantText(arena, tenant)), Db.text(try common.euiText(arena, dev_eui)),
    }, common.text_reader);
    const profile = switch (common.one([]const u8, profiles)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, profile, "B")) return .{ .ok = std.mem.eql(u8, profile, "A") and update.bit };
    var last: Data = .null;
    if (update.bit) {
        const found = try common.collect(?i64, arena, db, "SELECT CAST(strftime('%s', ?1) AS INTEGER) * 1000 + " ++
            "CAST(substr(strftime('%f', ?1), 4, 3) AS INTEGER)", &.{Db.text(received_at)}, OptInt{});
        if (found.len != 1) return .{ .err = .invalid_frame };
        const ms = found[0] orelse return .{ .err = .invalid_frame };
        if (ms < 0) return .{ .err = .invalid_frame };
        last = Db.int(ms);
    }
    const scope = try common.sessionArgs(arena, tenant, activation);
    try db.run("INSERT INTO device_class_b_state (tenant_id, activation_id, " ++
        "class_b_bit, ping_slot_periodicity, last_class_b_uplink_ms) " ++
        "VALUES (?, ?, ?, ?, ?) ON CONFLICT (tenant_id, activation_id) DO " ++
        "UPDATE SET class_b_bit = excluded.class_b_bit, " ++
        "ping_slot_periodicity = coalesce(excluded.ping_slot_periodicity, " ++
        "ping_slot_periodicity), last_class_b_uplink_ms = " ++
        "coalesce(excluded.last_class_b_uplink_ms, last_class_b_uplink_ms)", &.{
        scope[0], scope[1], Db.int(@intFromBool(update.bit)), common.nullableInt(update.periodicity), last,
    });
    return .{ .ok = false };
}

const Updated = struct { version: Revision, dev_eui: Eui64, dev_addr: DevAddr };

const updated_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Updated {
        const db = rows.db;
        return .{
            .version = try common.checked(db, Revision.ofInt64(rows.columnInt(0))),
            .dev_eui = try common.checked(db, Eui64.ofString(rows.columnText(1))),
            .dev_addr = try common.checked(db, DevAddr.ofInt64(rows.columnInt(2))),
        };
    }
}{};

fn acceptBody(db: *Db, arena: Allocator, class_b: ?ClassB, tenant: TenantId, activation: ActivationRef, frame: Frame, receptions: []const Uplink) Fault!Result(Accepted, Error) {
    const scope = try common.sessionArgs(arena, tenant, activation.id);
    const updated = try common.collect(Updated, arena, db, "UPDATE device_activations SET version = version + 1 WHERE " ++
        "tenant_id = ? AND activation_id = ? AND version = ? AND " ++
        "ended_at IS NULL AND EXISTS (SELECT 1 FROM device_sessions " ++
        "s JOIN devices d USING (tenant_id, dev_eui) JOIN tenants t " ++
        "USING (tenant_id) WHERE s.tenant_id = " ++
        "device_activations.tenant_id AND s.activation_id = " ++
        "device_activations.activation_id AND s.active = 1 AND " ++
        "d.enabled = 1 AND t.enabled = 1) RETURNING version, " ++
        "dev_eui, dev_addr", &.{ scope[0], scope[1], Db.int(activation.expected_version.toInt64()) }, updated_reader);
    switch (updated.len) {
        0 => return .{ .err = .stale_activation },
        1 => {},
        else => return common.storageFail(db, "unexpected activation update"),
    }
    const version = updated[0].version;
    const dev_eui = updated[0].dev_eui;
    const dev_addr = updated[0].dev_addr;
    const tenant_id = try common.tenantText(arena, tenant);
    const correlation_id = Db.int(frame.correlation_id.toInt64());
    try db.run("UPDATE device_sessions SET fcnt_up = ?, " ++
        "fcnt_up_initialized = 1, last_uplink_fingerprint = ?, " ++
        "last_uplink_correlation_id = ?, last_seen_at = ?, " ++
        "updated_at = CURRENT_TIMESTAMP WHERE tenant_id = ? AND " ++
        "activation_id = ?", &.{
        Db.int(frame.fcnt_up), common.blob(frame.fingerprint), correlation_id, Db.text(frame.received_at), scope[0], scope[1],
    });
    const port: Data, const payload: Data = if (frame.application_payload) |a|
        .{ Db.int(a.port), common.blob(a.payload) }
    else
        .{ .null, .null };
    const confirmed: Data, const expires: Data = switch (frame.acknowledgment) {
        .unconfirmed => .{ Db.int(0), .null },
        .confirmed => |c| .{ Db.int(1), Db.int(c.expires_at_ms) },
    };
    try db.run("INSERT INTO uplink_frames (tenant_id, activation_id, " ++
        "dev_eui, dev_addr, correlation_id, fcnt_up, fport, " ++
        "confirmed, ack_expires_at_ms, phy_payload, " ++
        "application_payload, received_at) VALUES (?, ?, ?, ?, ?, " ++
        "?, ?, ?, ?, ?, ?, ?)", &.{
        scope[0],                                    scope[1],
        Db.text(try common.euiText(arena, dev_eui)), Db.int(dev_addr.toInt64()),
        correlation_id,                              Db.int(frame.fcnt_up),
        port,                                        confirmed,
        expires,                                     common.blob(frame.phy_payload),
        payload,                                     Db.text(frame.received_at),
    });
    const uplink_id = db.lastInsertRowid();
    const unexpected_class_b_bit = switch (try updateClassB(db, arena, tenant, activation.id, dev_eui, frame.received_at, class_b)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    switch (frame.acknowledgment) {
        .unconfirmed => {},
        .confirmed => |c| try common.markAck(db, arena, tenant_id, activation.id, dev_eui, uplink_id, c.expires_at_ms),
    }
    for (receptions) |rx| try insertReception(db, arena, tenant_id, uplink_id, frame.received_at, rx);
    var application_sequence: ?i64 = null;
    if (frame.application_payload) |a| {
        const app_id = try common.deviceApplication(db, arena, tenant_id, dev_eui);
        const candidate: domain.Resolution.Candidate = .{ .tenant_id = tenant, .activation_id = activation.id, .dev_eui = dev_eui, .dev_addr = dev_addr };
        const schema = if (a.payload.len == 0) null else try resolveSchema(db, arena, tenant_id, uplink_id, dev_eui, a.port);
        application_sequence = try writeEvent(db, arena, tenant_id, app_id, candidate, uplink_id, frame, receptions, a.port, a.payload, schema);
    }
    return .{ .ok = .{ .uplink_id = uplink_id, .version = version, .application_sequence = application_sequence, .unexpected_class_b_bit = unexpected_class_b_bit } };
}

/// Persist a fresh, authenticated frame. The caller applies
/// `FcntUp.decide` first. Receptions are best first and belong to the
/// resolved tenant; `received_at` is the server's UTC timestamp. A
/// confirmed frame records its ACK obligation and expiry. `class_b`
/// updates the active Class B profile's per-activation state.
pub fn accept(db: *Db, arena: Allocator, class_b: ?ClassB, tenant: TenantId, activation: ActivationRef, frame: Frame, receptions: []const Uplink) Result(Accepted, Error) {
    const valid_class_b = if (class_b) |u| (if (u.periodicity) |p| p >= 0 and p <= 7 else true) else true;
    if (!(valid_class_b and validFrame(frame, receptions))) return .{ .err = .invalid_frame };
    return common.protectResult(Accepted, common.inTx(db, Result(Accepted, Error), acceptBody, .{ db, arena, class_b, tenant, activation, frame, receptions }));
}

// PORT STATUS
// source: lib/lns_store/lns_store.ml (module Uplink_tx)
// todos: 0    confidence: medium
// note: split out of the root; `?class_b` → leading `?ClassB` parameter;
//       `application_payload` pair → `ApplicationPayload`
