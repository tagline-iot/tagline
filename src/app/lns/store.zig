//! Durable LNS tenancy, configuration and LoRaWAN state storage (OCaml
//! `lib/lns_store/lns_store.ml`).
//!
//! Port shape: the root's transaction modules are separate files
//! (`store/join_tx.zig`, `store/uplink_tx.zig`, `store/downlink_tx.zig`)
//! sharing `store/common.zig`. Every function takes an arena for its
//! results; a storage fault is `error.Unavailable`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("store/common.zig");
const Db = common.Db;
const Data = common.Data;
const Fault = common.Fault;
const Failure = common.Failure;
const domain = common.domain;

pub const Rows = @import("store/rows.zig");
pub const Management = @import("store/management.zig");
pub const PayloadSchema = Management.PayloadSchema;
pub const PayloadBinding = Management.PayloadBinding;
pub const Tenant = Management.Tenant;
pub const ApiKeys = Management.ApiKeys;
pub const Schema = @import("store/schema.zig");
pub const Service = @import("store/service.zig");
pub const GatewayStatus = @import("store/gateway_status.zig");
pub const JoinTx = @import("store/join_tx.zig");
pub const UplinkTx = @import("store/uplink_tx.zig");
pub const DownlinkTx = @import("store/downlink_tx.zig");

/// Open the LNS database and apply pending migrations. The caller owns the
/// connection and closes it with `Db.close`.
pub const openDb = Schema.openDb;

pub const T = Db;
pub const Error = common.Error;
pub const Session = common.Session;
pub const SessionKeys = common.SessionKeys;

const blob_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Data {
        return switch (rows.columnData(0)) {
            .blob => |b| .{ .blob = try arena.dupe(u8, b) },
            else => |d| d,
        };
    }
}{};

fn cursorKeyBody(db: *Db, arena: Allocator, random: anytype) Failure![]const u8 {
    const found = try common.collect(Data, arena, db, "SELECT key FROM server_keys WHERE name = 'traffic_cursor'", &.{}, blob_reader);
    switch (found.len) {
        0 => {
            const key = try random.bytes(arena, 32);
            if (key.len != 32) return error.Unavailable;
            try db.run("INSERT INTO server_keys (name, key) VALUES " ++
                "('traffic_cursor', ?)", &.{common.blob(key)});
            return key;
        },
        1 => return switch (found[0]) {
            .blob => |key| if (key.len == 32) key else error.Unavailable,
            else => error.Unavailable,
        },
        else => return error.Unavailable,
    }
}

/// Load the database's cursor signing key. If absent, call
/// `random.bytes(arena, 32)` inside the writer transaction and persist the
/// result before returning. The caller must supply cryptographically
/// secure bytes. Storage failures and invalid key lengths are
/// `Unavailable`.
pub fn cursorKey(db: *Db, arena: Allocator, random: anytype) Error![]const u8 {
    return common.transact([]const u8, db, cursorKeyBody, .{ db, arena, random });
}

fn pruneBody(db: *Db, arena: Allocator, cutoff: f64, limit: i64) Failure!i64 {
    // CURRENT_TIMESTAMP stores UTC at whole-second precision. Round the
    // cutoff up to preserve the strict comparison for fractional times.
    try db.run("DELETE FROM application_events WHERE rowid IN (SELECT rowid FROM " ++
        "application_events WHERE created_at < datetime(?, 'unixepoch') " ++
        "ORDER BY created_at, rowid LIMIT ?)", &.{ .{ .float = @ceil(cutoff) }, Db.int(limit) });
    const deleted = try common.collect(i64, arena, db, "SELECT changes()", &.{}, common.int_reader);
    if (deleted.len != 1) return common.storageFail(db, "missing prune count");
    return deleted[0];
}

/// Delete up to `limit` events created strictly before `cutoff` (Unix
/// seconds) in one transaction and return the number deleted. Sequence
/// high-water marks are preserved. A nonpositive `limit` or nonfinite
/// `cutoff` is `error.InvalidArgument`.
pub fn pruneApplicationEvents(db: *Db, arena: Allocator, cutoff: f64, limit: i64) (error{InvalidArgument} || Error)!i64 {
    if (limit <= 0) return error.InvalidArgument;
    if (!std.math.isFinite(cutoff)) return error.InvalidArgument;
    return common.transact(i64, db, pruneBody, .{ db, arena, cutoff, limit });
}

fn RowReader(comptime R: type) type {
    return struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!R {
            return switch (try R.ofRow(arena, rows)) {
                .ok => |r| r,
                .err => common.storageFail(rows.db, "invalid persisted value"),
            };
        }
    };
}

fn resolveGatewayInner(db: *Db, arena: Allocator, gateway: domain.Eui64) Failure!Rows.Gateways {
    return common.one(Rows.Gateways, try common.collect(Rows.Gateways, arena, db, "SELECT " ++ Rows.Gateways.columns ++
        " FROM gateways WHERE gateway_eui = ? AND enabled = 1 AND tenant_id " ++
        "IN (SELECT tenant_id FROM tenants WHERE enabled = 1)", &.{Db.text(try common.euiText(arena, gateway))}, RowReader(Rows.Gateways){}));
}

/// Resolve an enabled gateway in an enabled tenant.
pub fn resolveGateway(db: *Db, arena: Allocator, gateway: domain.Eui64) Error!Rows.Gateways {
    return common.protect(Rows.Gateways, resolveGatewayInner(db, arena, gateway));
}

fn resolveJoinIdentityInner(db: *Db, arena: Allocator, join_eui: domain.Eui64, dev_eui: domain.Eui64) Failure!Rows.Devices {
    return common.one(Rows.Devices, try common.collect(Rows.Devices, arena, db, "SELECT " ++ Rows.Devices.columns ++
        " FROM devices WHERE join_eui = ? AND dev_eui = ? AND enabled = 1 AND " ++
        "tenant_id IN (SELECT tenant_id FROM tenants WHERE enabled = 1)", &.{
        Db.text(try common.euiText(arena, join_eui)), Db.text(try common.euiText(arena, dev_eui)),
    }, RowReader(Rows.Devices){}));
}

/// Resolve an enabled device in an enabled tenant.
pub fn resolveJoinIdentity(db: *Db, arena: Allocator, join_eui: domain.Eui64, dev_eui: domain.Eui64) Error!Rows.Devices {
    return common.protect(Rows.Devices, resolveJoinIdentityInner(db, arena, join_eui, dev_eui));
}

fn candidatesInner(db: *Db, arena: Allocator, addr: domain.DevAddr) Failure![]const Session {
    const max = domain.Resolution.max_candidates;
    const candidates = try common.collect(Session, arena, db, common.session_columns ++ common.session_source ++
        " AND s.dev_addr = ? ORDER BY s.tenant_id LIMIT ?", &.{ Db.int(addr.toInt64()), Db.int(max + 1) }, common.session_reader);
    if (candidates.len > max) return error.CandidateLimit;
    return candidates;
}

/// Return at most eight active candidates, or `CandidateLimit` on
/// overflow.
pub fn devAddrCandidates(db: *Db, arena: Allocator, addr: domain.DevAddr) Error![]const Session {
    return common.protect([]const Session, candidatesInner(db, arena, addr));
}

/// Reload an active session without its keys.
pub fn loadSession(db: *Db, arena: Allocator, tenant: domain.TenantId, activation: domain.ActivationId) Error!Session {
    return common.protect(Session, common.findSession(db, arena, tenant, activation));
}

const keys_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!SessionKeys {
        return .{
            .network_session_key = try arena.dupe(u8, rows.columnBlob(0)),
            .application_session_key = try arena.dupe(u8, rows.columnBlob(1)),
        };
    }
}{};

fn loadKeysInner(db: *Db, arena: Allocator, tenant: domain.TenantId, activation: domain.ActivationId) Failure!SessionKeys {
    const args = try common.sessionArgs(arena, tenant, activation);
    return common.one(SessionKeys, try common.collect(SessionKeys, arena, db, "SELECT s.network_session_key, s.application_session_key" ++
        common.session_source ++ common.session_scope, &args, keys_reader));
}

/// Read the active candidate's keys for authentication and decryption.
pub fn loadSessionKeys(db: *Db, arena: Allocator, tenant: domain.TenantId, activation: domain.ActivationId) Error!SessionKeys {
    return common.protect(SessionKeys, loadKeysInner(db, arena, tenant, activation));
}

// PORT STATUS
// source: lib/lns_store/lns_store.ml (+ .mli)
// todos: 0    confidence: medium
// note: Join_tx/Uplink_tx/Downlink_tx and the shared helpers are separate
//       files; `cursor_key ~random` takes a `random` value with
//       `bytes(arena, n)`; `Invalid_argument` → `error.InvalidArgument`
