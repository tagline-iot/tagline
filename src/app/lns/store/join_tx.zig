//! OCaml `Lns_store.Join_tx`: the join allocation snapshot and the
//! join-commit transaction.

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const Db = common.Db;
const Data = common.Data;
const Result = common.Result;
const Error = common.Error;
const Fault = common.Fault;
const domain = common.domain;
const TenantId = domain.TenantId;
const ActivationId = domain.ActivationId;
const CorrelationId = domain.CorrelationId;
const Eui64 = domain.Eui64;
const DevAddr = domain.DevAddr;
const ocaml_parse = @import("../../../lib/compat/ocaml_parse.zig");
const yojson = common.yojson;

pub const Allocation = struct {
    net_id: i64,
    next_nwk_addr: i64,
    active_dev_addrs: []const DevAddr,
};

pub const Accepted = struct {
    activation_id: ActivationId,
    dev_addr: DevAddr,
    keys: common.SessionKeys,
    next_nwk_addr: i64,
    fingerprint: []const u8,
    join_accept_payload: []const u8,
};

pub const Committed = enum { installed, already_committed };

fn deviceScope(arena: Allocator, tenant: TenantId, dev_eui: Eui64) Allocator.Error![2]Data {
    return .{ Db.text(try common.tenantText(arena, tenant)), Db.text(try common.euiText(arena, dev_eui)) };
}

const AllocationRow = struct { net_id: []const u8, next_addr: i64, dev_addr: ?DevAddr };

const allocation_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!AllocationRow {
        return .{
            .net_id = try arena.dupe(u8, rows.columnText(0)),
            .next_addr = rows.columnInt(1),
            .dev_addr = if (rows.isNull(2)) null else try common.checked(rows.db, DevAddr.ofInt64(rows.columnInt(2))),
        };
    }
}{};

fn loadAllocationInner(db: *Db, arena: Allocator, tenant: TenantId, dev_eui: Eui64) Fault!Result(Allocation, Error) {
    const scope = try deviceScope(arena, tenant, dev_eui);
    const args = [_]Data{ scope[0], scope[1], scope[0] };
    const rows = try common.collect(AllocationRow, arena, db,
        \\
        \\WITH RECURSIVE config AS (
        \\  SELECT n.net_id, coalesce(state.next_nwk_addr, 1) AS next_addr
        \\  FROM devices d
        \\  JOIN tenants t USING (tenant_id)
        \\  JOIN device_profiles p ON p.tenant_id = d.tenant_id AND p.id = d.device_profile_id
        \\  JOIN device_groups g ON g.tenant_id = p.tenant_id AND g.id = p.group_id
        \\  JOIN network_policies n ON n.tenant_id = g.tenant_id AND n.id = g.network_policy_id
        \\  LEFT JOIN tenant_dev_addr_state state ON state.tenant_id = d.tenant_id
        \\  WHERE d.tenant_id = ? AND d.dev_eui = ? AND d.enabled AND t.enabled
        \\    AND g.enabled AND n.enabled
        \\),
        \\candidates(addr, step) AS (
        \\  SELECT next_addr, 1 FROM config
        \\  UNION ALL
        \\  SELECT CASE addr WHEN 33554431 THEN 1 ELSE addr + 1 END, step + 1
        \\  FROM candidates WHERE step < 32
        \\),
        \\occupied AS (
        \\  SELECT s.dev_addr FROM candidates c
        \\  JOIN device_sessions s ON s.dev_addr = c.addr
        \\  WHERE s.tenant_id = ? AND s.active = 1
        \\)
        \\SELECT net_id, next_addr, dev_addr
        \\FROM config LEFT JOIN occupied ON true
        \\ORDER BY dev_addr
        \\
    , &args, allocation_reader);
    if (rows.len == 0) return .{ .err = .not_found };
    // OCaml `int_of_string ("0x" ^ net_id)`; a failure raised.
    const hex = try std.mem.concat(arena, u8, &.{ "0x", rows[0].net_id });
    const net_id = ocaml_parse.intOfString(hex) orelse return common.storageFail(db, "Failure(\"int_of_string\")");
    var addrs: std.ArrayList(DevAddr) = .empty;
    for (rows) |r| if (r.dev_addr) |a| try addrs.append(arena, a);
    return .{ .ok = .{ .net_id = net_id, .next_nwk_addr = rows[0].next_addr, .active_dev_addrs = addrs.items } };
}

/// Read the device network policy, tenant sequence and occupied addresses
/// among the next 32 private NetID candidates in one database snapshot.
pub fn loadAllocation(db: *Db, arena: Allocator, tenant: TenantId, dev_eui: Eui64) Result(Allocation, Error) {
    return common.protectResult(Allocation, loadAllocationInner(db, arena, tenant, dev_eui));
}

const InUse = struct {
    addrs: []const DevAddr,
    pub fn isInUse(self: InUse, address: DevAddr) bool {
        for (self.addrs) |a| if (a.eql(address)) return true;
        return false;
    }
};

const bool_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!bool {
        return rows.columnInt(0) != 0;
    }
}{};

const Params = struct {
    tenant: TenantId,
    dev_eui: Eui64,
    join_eui: Eui64,
    credential_ref: []const u8,
    expected_next_nwk_addr: i64,
    correlation_id: CorrelationId,
};

fn commitBody(db: *Db, arena: Allocator, p: Params, accepted: Accepted) Fault!Result(Committed, Error) {
    const scope = try deviceScope(arena, p.tenant, p.dev_eui);
    const tenant_data = scope[0];
    const activation = Db.int(accepted.activation_id.toInt64());
    const address = Db.int(accepted.dev_addr.toInt64());
    const fingerprint = common.blob(accepted.fingerprint);
    const payload = common.blob(accepted.join_accept_payload);
    const nwk_key = common.blob(accepted.keys.network_session_key);
    const app_key = common.blob(accepted.keys.application_session_key);

    const device_args = [_]Data{ scope[0], scope[1], Db.text(try common.euiText(arena, p.join_eui)), Db.text(p.credential_ref) };
    switch (try common.countRows(db,
        \\
        \\SELECT 1 FROM devices d JOIN tenants t USING (tenant_id)
        \\WHERE d.tenant_id = ? AND d.dev_eui = ? AND d.join_eui = ?
        \\  AND d.join_credential_ref = ? AND d.enabled AND t.enabled
        \\
    , &device_args)) {
        0 => return .{ .err = .not_found },
        1 => {},
        else => return .{ .err = .unavailable },
    }
    const match_args = [_]Data{ scope[1], address, fingerprint, payload, nwk_key, app_key, tenant_data, activation };
    const matches = try common.collect(bool, arena, db,
        \\
        \\SELECT s.active AND a.ended_at IS NULL
        \\  AND s.dev_eui = ? AND s.dev_addr = ?
        \\  AND a.join_request_fingerprint IS ? AND a.join_accept_payload IS ?
        \\  AND s.network_session_key = ? AND s.application_session_key = ?
        \\FROM device_activations a JOIN device_sessions s USING (tenant_id, activation_id)
        \\WHERE a.tenant_id = ? AND a.activation_id = ?
        \\
    , &match_args, bool_reader);
    switch (matches.len) {
        0 => {},
        1 => return if (matches[0]) .{ .ok = .already_committed } else .{ .err = .stale_activation },
        else => return .{ .err = .unavailable },
    }
    const allocation = switch (try loadAllocationInner(db, arena, p.tenant, p.dev_eui)) {
        .ok => |a| a,
        .err => |e| return .{ .err = e },
    };
    const selected_ok = if (domain.DevAddrAlloc.allocate(allocation.next_nwk_addr, InUse{ .addrs = allocation.active_dev_addrs })) |candidate|
        candidate.dev_addr.eql(accepted.dev_addr) and candidate.next_sequence == accepted.next_nwk_addr
    else |_|
        false;
    if (allocation.net_id != 0 or allocation.next_nwk_addr != p.expected_next_nwk_addr or !selected_ok)
        return .{ .err = .stale_activation };

    try db.run(
        \\
        \\UPDATE device_activations SET ended_at = CURRENT_TIMESTAMP, end_reason = 'rejoined'
        \\WHERE tenant_id = ? AND dev_eui = ? AND ended_at IS NULL
        \\
    , &scope);
    try db.run(
        \\
        \\UPDATE device_sessions SET active = 0, updated_at = CURRENT_TIMESTAMP
        \\WHERE tenant_id = ? AND dev_eui = ? AND active = 1
        \\
    , &scope);
    try db.run(
        \\
        \\INSERT INTO device_sessions
        \\  (tenant_id, dev_eui, activation_id, dev_addr, network_session_key, application_session_key)
        \\VALUES (?, ?, ?, ?, ?, ?)
        \\
    , &.{ scope[0], scope[1], activation, address, nwk_key, app_key });
    try db.run(
        \\
        \\INSERT INTO device_activations
        \\  (tenant_id, dev_eui, activation_id, dev_addr, join_request_fingerprint, join_accept_payload)
        \\VALUES (?, ?, ?, ?, ?, ?)
        \\
    , &.{ scope[0], scope[1], activation, address, fingerprint, payload });
    try db.run(
        \\
        \\INSERT INTO tenant_dev_addr_state (tenant_id, next_nwk_addr) VALUES (?, ?)
        \\ON CONFLICT (tenant_id) DO UPDATE SET next_nwk_addr = excluded.next_nwk_addr,
        \\  updated_at = CURRENT_TIMESTAMP
        \\
    , &.{ tenant_data, Db.int(accepted.next_nwk_addr) });
    const tenant_id = try common.tenantText(arena, p.tenant);
    const app_id = try common.deviceApplication(db, arena, tenant_id, p.dev_eui);
    const activation_id = try common.decimal(arena, accepted.activation_id.toInt64());
    const members = [_]yojson.Value.Member{
        .{ .key = "version", .value = .{ .int = 1 } },
        .{ .key = "event_id", .value = .{ .string = try std.mem.concat(arena, u8, &.{ "join-", activation_id }) } },
        .{ .key = "dev_eui", .value = .{ .string = try common.euiText(arena, p.dev_eui) } },
        .{ .key = "activation_id", .value = .{ .string = activation_id } },
        .{ .key = "dev_addr", .value = .{ .string = try common.devAddrText(arena, accepted.dev_addr) } },
    };
    const payload_json = try common.jsonString(db, arena, .{ .assoc = &members });
    _ = try common.insertApplicationEvent(db, arena, null, tenant_id, app_id, p.correlation_id.toInt64(), "application.join", payload_json);
    return .{ .ok = .installed };
}

/// Install the authenticated join response, retire the previous session,
/// advance the allocator and record the application join event in one
/// writer transaction. Replaying the current activation leaves counters
/// and allocator state intact and creates no additional event. A changed
/// allocation or a superseded activation returns `stale_activation`.
/// Serialize fresh join exchanges per tenant.
pub fn commit(
    db: *Db,
    arena: Allocator,
    tenant: TenantId,
    dev_eui: Eui64,
    join_eui: Eui64,
    credential_ref: []const u8,
    expected_next_nwk_addr: i64,
    correlation_id: CorrelationId,
    accepted: Accepted,
) Result(Committed, Error) {
    const payload_size = accepted.join_accept_payload.len;
    if (accepted.fingerprint.len != 32 or accepted.keys.network_session_key.len != 16 or
        accepted.keys.application_session_key.len != 16 or (payload_size != 17 and payload_size != 33) or
        accepted.next_nwk_addr < 1 or accepted.next_nwk_addr > 0x1ff_ffff or
        expected_next_nwk_addr < 1 or expected_next_nwk_addr > 0x1ff_ffff)
        return .{ .err = .invalid_frame };
    const p: Params = .{
        .tenant = tenant,
        .dev_eui = dev_eui,
        .join_eui = join_eui,
        .credential_ref = credential_ref,
        .expected_next_nwk_addr = expected_next_nwk_addr,
        .correlation_id = correlation_id,
    };
    return common.protectResult(Committed, common.inTx(db, Result(Committed, Error), commitBody, .{ db, arena, p, accepted }));
}

// PORT STATUS
// source: lib/lns_store/lns_store.ml (module Join_tx)
// todos: 0    confidence: medium
// note: split out of the root; `is_in_use` closure → `InUse` struct
