//! Definitions shared by the `lns_store.ml` root and its transaction
//! modules (`join_tx.zig`, `uplink_tx.zig`, `downlink_tx.zig`): the errors,
//! sessions, the transaction plumbing and the
//! application-event and ACK writers.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Db = @import("../../../lib/db/lns_storage.zig").Db;
const GatewayCore = @import("lorawan").gateway_core;
pub const Data = Db.Data;
pub const domain = @import("../domain.zig");
const TenantId = domain.TenantId;
const ActivationId = domain.ActivationId;
const Revision = domain.Revision;
const Eui64 = domain.Eui64;
const DevAddr = domain.DevAddr;

/// What the radio path's store functions report. Every storage and
/// allocation fault is `Unavailable`.
pub const Error = error{
    NotFound,
    StaleActivation,
    CandidateLimit,
    InvalidFrame,
    InvalidTransition,
    CounterExhausted,
    DeadlinePassed,
    Unavailable,
};

pub const Session = struct {
    candidate: domain.Resolution.Candidate,
    version: Revision,
    uplink_counter: domain.FcntUp.State,
    /// The last counters of frames without and with application data. A
    /// LoRaWAN 1.0.x device has one counter for both.
    n_fcnt_down: i64,
    a_fcnt_down: i64,

    /// The counter of the next downlink of any kind. A device ignores a
    /// frame whose counter is not above that of the last one it took.
    pub fn nextDownlinkCounter(self: Session) error{CounterExhausted}!i64 {
        const last = @max(self.n_fcnt_down, self.a_fcnt_down);
        return if (last >= 0xffff_ffff) error.CounterExhausted else last + 1;
    }
};

pub const SessionKeys = struct {
    network_session_key: []const u8,
    application_session_key: []const u8,
};

const query = @import("../../../lib/db/lns_storage.zig").Query;
pub const Fault = query.Fault;
/// What the body of a store function returns; `protect` narrows it to `Error`.
pub const Failure = Fault || Error;
pub const storageFail = query.storageFail;

/// OCaml `checked`.
pub fn checked(db: *Db, value: anytype) error{Db}!@typeInfo(@TypeOf(value)).error_union.payload {
    return value catch storageFail(db, "invalid persisted value");
}

/// OCaml `protect_result`: any fault is `Unavailable`.
pub fn protect(comptime T: type, result: Failure!T) Error!T {
    return result catch |e| switch (e) {
        error.Db, error.OutOfMemory => error.Unavailable,
        else => |failure| failure,
    };
}

pub const inTx = query.inTx;

/// Run `body` in one transaction. Any error rolls back what it wrote.
pub fn transact(comptime T: type, db: *Db, comptime body: anytype, args: anytype) Error!T {
    return protect(T, inTx(db, T, body, args));
}

pub fn one(comptime T: type, items: []const T) Error!T {
    return switch (items.len) {
        0 => error.NotFound,
        1 => items[0],
        else => error.Unavailable,
    };
}

pub const collect = query.collect;
pub const countRows = query.countRows;
pub const int_reader = query.int_reader;
pub const text_reader = query.text_reader;

pub const optionalNumber = query.optionalNumber;
pub const nullableInt = query.nullableInt;
pub const blob = query.blob;

pub fn tenantText(arena: Allocator, tenant: TenantId) Allocator.Error![]const u8 {
    return arena.dupe(u8, tenant.toString());
}

pub fn euiText(arena: Allocator, id: Eui64) Allocator.Error![]const u8 {
    const s = id.toString();
    return arena.dupe(u8, &s);
}

pub fn decimal(arena: Allocator, n: i64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{n});
}

pub fn devAddrText(arena: Allocator, addr: DevAddr) Allocator.Error![]const u8 {
    const s = addr.toString();
    return arena.dupe(u8, &s);
}

pub fn jsonString(db: *Db, arena: Allocator, value: yojson.Value) Fault![]const u8 {
    return yojson.toString(arena, value) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NonStandardFloat => storageFail(db, "Yojson.Json_error"),
    };
}

pub const yojson = @import("compat").yojson;

pub const session_source = " FROM device_sessions s JOIN device_activations a USING (tenant_id, " ++
    "activation_id) JOIN devices d ON d.tenant_id = s.tenant_id AND d.dev_eui = " ++
    "s.dev_eui JOIN tenants t ON t.tenant_id = s.tenant_id WHERE s.active = 1 " ++
    "AND a.ended_at IS NULL AND d.enabled = 1 AND t.enabled = 1";

pub const session_columns = "SELECT s.tenant_id, s.activation_id, s.dev_eui, s.dev_addr, a.version, " ++
    "s.fcnt_up, s.last_uplink_fingerprint, s.n_fcnt_down, s.a_fcnt_down";

pub const session_scope = " AND s.tenant_id = ? AND s.activation_id = ?";

pub const session_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Session {
        const db = rows.db;
        const uplink_counter: domain.FcntUp.State = switch (rows.columnData(6)) {
            .null => .uninitialized,
            .blob => |fingerprint| .{ .accepted = .{ .fcnt = rows.columnInt(5), .fingerprint = try arena.dupe(u8, fingerprint) } },
            else => return storageFail(db, "invalid counter fingerprint"),
        };
        return .{
            .candidate = .{
                .tenant_id = try checked(db, TenantId.ofString(rows.columnText(0))),
                .activation_id = try checked(db, ActivationId.ofInt64(rows.columnInt(1))),
                .dev_eui = try checked(db, Eui64.ofString(rows.columnText(2))),
                .dev_addr = try checked(db, DevAddr.ofInt64(rows.columnInt(3))),
            },
            .version = try checked(db, Revision.ofInt64(rows.columnInt(4))),
            .uplink_counter = uplink_counter,
            .n_fcnt_down = rows.columnInt(7),
            .a_fcnt_down = rows.columnInt(8),
        };
    }
}{};

pub fn sessionArgs(arena: Allocator, tenant: TenantId, activation: ActivationId) Allocator.Error![2]Data {
    return .{ Db.text(try tenantText(arena, tenant)), Db.int(activation.toInt64()) };
}

/// The active session of `activation`, or `NotFound`.
pub fn findSession(db: *Db, arena: Allocator, tenant: TenantId, activation: ActivationId) Failure!Session {
    const args = try sessionArgs(arena, tenant, activation);
    return one(Session, try collect(Session, arena, db, session_columns ++ session_source ++ session_scope, &args, session_reader));
}

pub fn deviceApplication(db: *Db, arena: Allocator, tenant_id: []const u8, dev_eui: Eui64) Fault![]const u8 {
    const args = [_]Data{ Db.text(tenant_id), Db.text(try euiText(arena, dev_eui)) };
    const found = try collect([]const u8, arena, db, "SELECT p.application_id FROM devices d JOIN device_profiles p ON " ++
        "p.tenant_id = d.tenant_id AND p.id = d.device_profile_id WHERE " ++
        "d.tenant_id = ? AND d.dev_eui = ?", &args, text_reader);
    if (found.len != 1) return storageFail(db, "missing application");
    return found[0];
}

/// Append an application event under the tenant's next sequence number.
/// `now_ms` sets `created_at`; without it the column default applies.
pub fn insertApplicationEvent(db: *Db, arena: Allocator, now_ms: ?i64, tenant_id: []const u8, app_id: []const u8, correlation_id: i64, event_type: []const u8, payload_json: []const u8) Fault!i64 {
    const seq = try collect(i64, arena, db, "INSERT INTO application_event_sequences (tenant_id, last_sequence) " ++
        "VALUES (?, 1) ON CONFLICT (tenant_id) DO UPDATE SET last_sequence = " ++
        "last_sequence + 1 RETURNING last_sequence", &.{Db.text(tenant_id)}, int_reader);
    if (seq.len != 1) return storageFail(db, "allocation of application sequence failed");
    const sequence = seq[0];
    const columns = "INSERT INTO application_events (tenant_id, application_id, " ++
        "correlation_id, event_type, sequence, payload_json";
    if (now_ms) |ms| {
        try db.run(columns ++ ", created_at) VALUES (?, ?, ?, ?, ?, ?, strftime('%Y-%m-%d " ++
            "%H:%M:%f', ? / 1000.0, 'unixepoch'))", &.{
            Db.text(tenant_id), Db.text(app_id),       Db.int(correlation_id), Db.text(event_type),
            Db.int(sequence),   Db.text(payload_json), Db.int(ms),
        });
    } else {
        try db.run(columns ++ ") VALUES (?, ?, ?, ?, ?, ?)", &.{
            Db.text(tenant_id), Db.text(app_id),       Db.int(correlation_id), Db.text(event_type),
            Db.int(sequence),   Db.text(payload_json),
        });
    }
    return sequence;
}

/// Record the ACK obligation of a confirmed uplink on the next eligible
/// queued downlink, or queue an ACK-only frame.
pub fn markAck(db: *Db, arena: Allocator, tenant_id: []const u8, activation: ActivationId, dev_eui: Eui64, uplink_id: i64, expires_at_ms: i64) Fault!void {
    const device = Db.text(try euiText(arena, dev_eui));
    const activation_id = Db.int(activation.toInt64());
    const expiry = Db.int(expires_at_ms);
    const args = [_]Data{ expiry, Db.int(uplink_id), activation_id, Db.text(tenant_id), Db.text(tenant_id), device, activation_id, expiry };
    const updated = try collect(i64, arena, db, "UPDATE downlink_queue SET ack_required = 1, ack_expires_at_ms = ?, " ++
        "ack_uplink_id = ?, activation_id = coalesce(activation_id, ?) WHERE " ++
        "tenant_id = ? AND id = (SELECT id FROM downlink_queue WHERE tenant_id = " ++
        "? AND dev_eui = ? AND (activation_id IS NULL OR activation_id = ?) AND " ++
        "status = 'queued' AND ack_uplink_id IS NULL AND (expires_at_ms IS NULL " ++
        "OR expires_at_ms >= ?) ORDER BY priority = 'high' DESC, created_at_ms, " ++
        "id LIMIT 1) RETURNING id", &args, int_reader);
    switch (updated.len) {
        1 => {},
        0 => try db.run("INSERT INTO downlink_queue (tenant_id, dev_eui, activation_id, " ++
            "payload, priority, status, created_at_ms, ack_required, " ++
            "ack_expires_at_ms, ack_uplink_id) VALUES (?, ?, ?, x'', 'high', " ++
            "'queued', ?, 1, ?, ?)", &.{ Db.text(tenant_id), device, activation_id, expiry, expiry, Db.int(uplink_id) }),
        else => return storageFail(db, "unexpected ACK obligation update"),
    }
}

/// OCaml `data_rate`: "SF<sf>BW<kHz>" or the FSK bit rate.
pub fn dataRateText(arena: Allocator, rate: GatewayCore.DataRate) Allocator.Error![]const u8 {
    return switch (rate) {
        .lora => |l| std.fmt.allocPrint(arena, "SF{d}BW{d}", .{ l.spreading_factor, @divTrunc(l.bandwidth_hz, 1000) }),
        .fsk => |f| decimal(arena, f.bitrate),
    };
}
