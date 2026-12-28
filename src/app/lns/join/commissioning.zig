//! Tenant-scoped commissioning in the private join database (OCaml
//! `lib/lns_join/commissioning.ml`): credentials, LoRaWAN 1.0.4 join
//! handling and Join-Accept handoffs.
//!
//! Every function takes an `arena` for its results. A storage fault is
//! `Error.unavailable`; no AppKey, session key or key proof ever appears in
//! an error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lns_storage = @import("../../../lib/db/lns_storage.zig");
const Db = lns_storage.Db;
const Data = Db.Data;
const query = lns_storage.Query;
const Fault = query.Fault;
const Result = @import("compat").Result;
const crypto = @import("lorawan").crypto;
const codec = @import("lorawan").codec;
const domain = @import("../domain.zig");
const Slug = @import("../domain/slug.zig").Slug("Slug");
const schema = @import("schema.zig");
const TenantId = domain.TenantId;
const Eui64 = domain.Eui64;
const DevAddr = domain.DevAddr;
const Key = crypto.Key;

pub const T = Db;

pub const State = union(enum) {
    prepared,
    active: struct { activated_at: i64 },
};

pub const Credential = struct {
    tenant_id: TenantId,
    dev_eui: Eui64,
    join_eui: Eui64,
    credential_ref: []const u8,
    created_at: i64,
    state: State,
};

pub const Error = union(enum) {
    invalid_argument: struct { field: []const u8, reason: []const u8 },
    not_found,
    conflict: []const u8,
    resource_in_use: []const []const u8,
    consumed_dev_nonces,
    credential_not_active,
    unavailable,
};

/// The monotonic clock in milliseconds (OCaml `unit -> int64`). It must
/// share the time base of the RX1 deadlines.
pub const Clock = struct {
    context: ?*const anyopaque = null,
    now_ms: *const fn (?*const anyopaque) i64,

    pub fn read(self: Clock) i64 {
        return self.now_ms(self.context);
    }

    /// A clock that reads `value.*` (tests and fixed instants).
    pub fn fixed(value: *const i64) Clock {
        return .{ .context = value, .now_ms = struct {
            fn f(ctx: ?*const anyopaque) i64 {
                const p: *const i64 = @ptrCast(@alignCast(ctx.?));
                return p.*;
            }
        }.f };
    }
};

fn invalidArg(comptime field: []const u8, comptime reason: []const u8) Error {
    return .{ .invalid_argument = .{ .field = field, .reason = reason } };
}

fn protectResult(comptime V: type, result: Fault!Result(V, Error)) Result(V, Error) {
    return result catch .{ .err = .unavailable };
}

/// Open the join database with every migration. The caller closes it.
pub fn openDb(gpa: Allocator, path: []const u8) Result(Db, Error) {
    return switch (Db.open(gpa, path, &schema.migrations)) {
        .ok => |db| .{ .ok = db },
        .err => .{ .err = .unavailable },
    };
}

pub fn close(db: *Db) void {
    db.close();
}

fn printable(value: []const u8, max: usize) bool {
    if (value.len == 0 or value.len > max) return false;
    for (value) |c| if (c < '!' or c > '~') return false;
    return true;
}

fn requestIdValid(request_id: []const u8) ?Error {
    return if (printable(request_id, 128)) null else invalidArg("ctx.request_id", "malformed");
}

fn refValid(credential_ref: []const u8) ?Error {
    return if (printable(credential_ref, 64)) null else invalidArg("credential_ref", "malformed");
}

fn tenantData(arena: Allocator, tenant_id: TenantId) Allocator.Error!Data {
    return Db.text(try arena.dupe(u8, tenant_id.toString()));
}

fn euiData(arena: Allocator, value: Eui64) Allocator.Error!Data {
    const text = value.toString();
    return Db.text(try arena.dupe(u8, &text));
}

fn corrupt(db: *Db) error{Db} {
    return query.storageFail(db, "invalid commissioning row");
}

fn readCredential(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, rows: *const Db.Rows, offset: usize) Fault!Credential {
    const credential_ref = try arena.dupe(u8, rows.columnText(offset));
    const join_eui = Eui64.ofString(rows.columnText(offset + 1)) catch return corrupt(db);
    const created_at = rows.columnInt(offset + 2);
    const state: State = switch (rows.columnData(offset + 3)) {
        .null => .prepared,
        .int => |activated_at| .{ .active = .{ .activated_at = activated_at } },
        else => return corrupt(db),
    };
    return .{ .tenant_id = tenant_id, .dev_eui = dev_eui, .join_eui = join_eui, .credential_ref = credential_ref, .created_at = created_at, .state = state };
}

fn resultColumns(arena: Allocator, credential: ?Credential) Allocator.Error![4]Data {
    const c = credential orelse return .{ .null, .null, .null, .null };
    return .{
        Db.text(c.credential_ref),
        try euiData(arena, c.join_eui),
        Db.int(c.created_at),
        switch (c.state) {
            .prepared => .null,
            .active => |a| Db.int(a.activated_at),
        },
    };
}

/// Keep only a domain-separated verifier for prepare retries, including
/// retries after deletion. The original AppKey lives in join_credentials.
fn keyProof(arena: Allocator, key: *const Key, credential_ref: []const u8) Allocator.Error![16]u8 {
    const message = try std.mem.concat(arena, u8, &.{ "lns-join:prepare-retry:", credential_ref });
    return crypto.Cmac.mac(key, message);
}

const Saved = Result(?Credential, Error);

const SavedReader = struct {
    db: *Db,
    tenant_id: TenantId,
    dev_eui: Eui64,
    target: []const u8,
    app_key: ?*const Key,

    pub fn read(self: SavedReader, arena: Allocator, rows: *const Db.Rows) Fault!Saved {
        const credential: ?Credential = if (rows.isNull(3)) null else try readCredential(self.db, arena, self.tenant_id, self.dev_eui, rows, 3);
        const same_key = blk: {
            const proof = rows.columnData(2);
            if (self.app_key) |key| {
                const saved = credential orelse break :blk false;
                if (proof != .blob) break :blk false;
                const expected = try keyProof(arena, key, saved.credential_ref);
                break :blk crypto.ctEqual(proof.blob, &expected);
            }
            break :blk proof == .null;
        };
        const device = self.dev_eui.toString();
        if (std.mem.eql(u8, &device, rows.columnText(0)) and std.mem.eql(u8, self.target, rows.columnText(1)) and same_key)
            return .{ .ok = credential };
        return .{ .err = .{ .conflict = "request_id_reused" } };
    }
};

const RequestArgs = struct {
    method_name: []const u8,
    request_id: []const u8,
    tenant_id: TenantId,
    dev_eui: Eui64,
    target: []const u8,
    app_key: ?*const Key,
};

fn withRequestBody(db: *Db, arena: Allocator, r: RequestArgs, comptime apply: anytype, apply_args: anytype) Fault!Saved {
    const tenant = try tenantData(arena, r.tenant_id);
    const scope = [_]Data{ tenant, Db.text(r.method_name), Db.text(r.request_id) };
    const saved = try query.collect(Saved, arena, db,
        \\
        \\SELECT dev_eui, target, key_proof, result_ref, result_join_eui, result_created_at, result_activated_at
        \\FROM commissioning_requests
        \\WHERE tenant_id = ? AND method = ? AND request_id = ?
        \\
    , &scope, SavedReader{ .db = db, .tenant_id = r.tenant_id, .dev_eui = r.dev_eui, .target = r.target, .app_key = r.app_key });
    switch (saved.len) {
        0 => {},
        1 => return saved[0],
        else => return corrupt(db),
    }
    const credential = switch (try @call(.auto, apply, apply_args)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    var proof_bytes: [16]u8 = undefined;
    const proof: Data = if (r.app_key) |key| blk: {
        const c = credential orelse return corrupt(db);
        proof_bytes = try keyProof(arena, key, c.credential_ref);
        break :blk query.blob(&proof_bytes);
    } else .null;
    const result = try resultColumns(arena, credential);
    try db.run(
        \\
        \\INSERT INTO commissioning_requests
        \\  (tenant_id, method, request_id, dev_eui, target, key_proof, result_ref, result_join_eui, result_created_at, result_activated_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        \\
    , &.{ scope[0], scope[1], scope[2], try euiData(arena, r.dev_eui), Db.text(r.target), proof, result[0], result[1], result[2], result[3] });
    return .{ .ok = credential };
}

/// Replay a successful mutation by tenant, method and request ID, or apply
/// it and record its result, in one transaction.
fn withRequest(db: *Db, arena: Allocator, r: RequestArgs, comptime apply: anytype, apply_args: anytype) Saved {
    if (requestIdValid(r.request_id)) |e| return .{ .err = e };
    return protectResult(?Credential, query.inTx(db, Saved, withRequestBody, .{ db, arena, r, apply, apply_args }));
}

fn requireResult(result: Saved) Result(Credential, Error) {
    return switch (result) {
        .ok => |c| if (c) |credential| .{ .ok = credential } else .{ .err = .unavailable },
        .err => |e| .{ .err = e },
    };
}

fn prepareApply(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, join_eui: Eui64, key: *const Key) Fault!Saved {
    const tenant = try tenantData(arena, tenant_id);
    const device = try euiData(arena, dev_eui);
    if (try query.countRows(db, "SELECT 1 FROM join_credentials WHERE tenant_id = ? AND dev_eui = ?", &.{ tenant, device }) != 0)
        return .{ .err = .{ .conflict = "already_exists" } };
    const refs = try query.collect([]const u8, arena, db, "SELECT lower(hex(randomblob(16)))", &.{}, query.text_reader);
    if (refs.len != 1) return corrupt(db);
    const created_at = Db.nowMs();
    try db.run(
        \\
        \\INSERT INTO join_credentials
        \\  (tenant_id, dev_eui, join_eui, credential_ref, app_key, state, created_at)
        \\VALUES (?, ?, ?, ?, ?, 'prepared', ?)
        \\
    , &.{ tenant, device, try euiData(arena, join_eui), Db.text(refs[0]), query.blob(key.unsafeBytes()), Db.int(created_at) });
    return .{ .ok = Credential{ .tenant_id = tenant_id, .dev_eui = dev_eui, .join_eui = join_eui, .credential_ref = refs[0], .created_at = created_at, .state = .prepared } };
}

/// Store the 16-byte AppKey and return the prepared credential metadata.
/// Successful mutations replay their original result by tenant, method and
/// request ID. Reusing an ID with different arguments is a conflict.
pub fn prepareCredential(db: *Db, arena: Allocator, request_id: []const u8, tenant_id: TenantId, dev_eui: Eui64, join_eui: Eui64, app_key: []const u8) Result(Credential, Error) {
    const key = switch (Key.ofString(app_key)) {
        .ok => |k| k,
        .err => return .{ .err = invalidArg("credential.app_key", "wrong_length") },
    };
    const target = join_eui.toString();
    return requireResult(withRequest(db, arena, .{
        .method_name = "prepare",
        .request_id = request_id,
        .tenant_id = tenant_id,
        .dev_eui = dev_eui,
        .target = &target,
        .app_key = &key,
    }, prepareApply, .{ db, arena, tenant_id, dev_eui, join_eui, &key }));
}

const FoundReader = struct {
    db: *Db,
    tenant_id: TenantId,
    dev_eui: Eui64,

    pub fn read(self: FoundReader, arena: Allocator, rows: *const Db.Rows) Fault!Result(Credential, Error) {
        const device = self.dev_eui.toString();
        if (!std.mem.eql(u8, &device, rows.columnText(4))) return .{ .err = .{ .conflict = "credential_mismatch" } };
        return .{ .ok = try readCredential(self.db, arena, self.tenant_id, self.dev_eui, rows, 0) };
    }
};

fn findCredential(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8) Fault!Result(Credential, Error) {
    const found = try query.collect(Result(Credential, Error), arena, db,
        \\
        \\SELECT credential_ref, join_eui, created_at, activated_at, dev_eui
        \\FROM join_credentials
        \\WHERE tenant_id = ? AND credential_ref = ?
        \\
    , &.{ try tenantData(arena, tenant_id), Db.text(credential_ref) }, FoundReader{ .db = db, .tenant_id = tenant_id, .dev_eui = dev_eui });
    return switch (found.len) {
        0 => .{ .err = .not_found },
        1 => found[0],
        else => corrupt(db),
    };
}

fn activateApply(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8) Fault!Saved {
    var credential = switch (try findCredential(db, arena, tenant_id, dev_eui, credential_ref)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    switch (credential.state) {
        .active => return .{ .ok = credential },
        .prepared => {
            const activated_at = Db.nowMs();
            try db.run(
                \\
                \\UPDATE join_credentials SET state = 'active', activated_at = ?
                \\WHERE tenant_id = ? AND dev_eui = ? AND credential_ref = ?
                \\
            , &.{ Db.int(activated_at), try tenantData(arena, tenant_id), try euiData(arena, dev_eui), Db.text(credential_ref) });
            credential.state = .{ .active = .{ .activated_at = activated_at } };
            return .{ .ok = credential };
        },
    }
}

pub fn activateCredential(db: *Db, arena: Allocator, request_id: []const u8, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8) Result(Credential, Error) {
    if (refValid(credential_ref)) |e| return .{ .err = e };
    return requireResult(withRequest(db, arena, .{
        .method_name = "activate",
        .request_id = request_id,
        .tenant_id = tenant_id,
        .dev_eui = dev_eui,
        .target = credential_ref,
        .app_key = null,
    }, activateApply, .{ db, arena, tenant_id, dev_eui, credential_ref }));
}

fn updateJoinEuiApply(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8, join_eui: Eui64) Fault!Saved {
    var credential = switch (try findCredential(db, arena, tenant_id, dev_eui, credential_ref)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    try db.run("UPDATE join_credentials SET join_eui = ? WHERE tenant_id = ? AND " ++
        "dev_eui = ? AND credential_ref = ?", &.{ try euiData(arena, join_eui), try tenantData(arena, tenant_id), try euiData(arena, dev_eui), Db.text(credential_ref) });
    credential.join_eui = join_eui;
    return .{ .ok = credential };
}

/// Change the JoinEUI for future joins while keeping the credential and
/// anti-replay history. Replays return the original result.
pub fn updateCredentialJoinEui(db: *Db, arena: Allocator, request_id: []const u8, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8, join_eui: Eui64) Result(Credential, Error) {
    if (refValid(credential_ref)) |e| return .{ .err = e };
    const join_text = join_eui.toString();
    const target = std.mem.concat(arena, u8, &.{ credential_ref, ":", &join_text }) catch return .{ .err = .unavailable };
    return requireResult(withRequest(db, arena, .{
        .method_name = "update_join_eui",
        .request_id = request_id,
        .tenant_id = tenant_id,
        .dev_eui = dev_eui,
        .target = target,
        .app_key = null,
    }, updateJoinEuiApply, .{ db, arena, tenant_id, dev_eui, credential_ref, join_eui }));
}

fn deleteApply(db: *Db, arena: Allocator, protect_join_state: bool, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8) Fault!Saved {
    switch (try findCredential(db, arena, tenant_id, dev_eui, credential_ref)) {
        .ok => {},
        .err => |e| return .{ .err = e },
    }
    const scope = [_]Data{ try tenantData(arena, tenant_id), try euiData(arena, dev_eui) };
    const ids = try query.collect([]const u8, arena, db,
        \\
        \\SELECT id
        \\FROM join_accept_handoffs
        \\WHERE tenant_id = ? AND dev_eui = ?
        \\  AND (? OR status IN ('planned', 'submitted'))
        \\ORDER BY id LIMIT 20
        \\
    , &.{ scope[0], scope[1], Db.int(@intFromBool(protect_join_state)) }, query.text_reader);
    if (ids.len != 0) return .{ .err = .{ .resource_in_use = ids } };
    if (protect_join_state) {
        const consumed = try query.countRows(db,
            \\
            \\SELECT 1 FROM device_join_state AS state
            \\WHERE tenant_id = ? AND dev_eui = ?
            \\  AND (last_dev_nonce IS NOT NULL OR EXISTS (
            \\    SELECT 1 FROM used_dev_nonces AS used
            \\    WHERE used.tenant_id = state.tenant_id AND used.dev_eui = state.dev_eui
            \\  ))
            \\
        , &scope);
        if (consumed != 0) return .{ .err = .consumed_dev_nonces };
        try db.run("DELETE FROM device_join_state WHERE tenant_id = ? AND " ++
            "dev_eui = ?", &scope);
    }
    try db.run(
        \\
        \\DELETE
        \\FROM join_credentials
        \\WHERE tenant_id = ? AND dev_eui = ? AND credential_ref = ?
        \\
    , &.{ scope[0], scope[1], Db.text(credential_ref) });
    return .{ .ok = null };
}

/// By default, preserve nonce history and block on pending handoffs. With
/// `protect_join_state`, block on all retained handoffs or consumed
/// DevNonces and remove unused join state. `resource_in_use` carries up to
/// 20 blocking handoff IDs in order.
pub fn deleteCredential(db: *Db, arena: Allocator, protect_join_state: bool, request_id: []const u8, tenant_id: TenantId, dev_eui: Eui64, credential_ref: []const u8) Result(void, Error) {
    if (refValid(credential_ref)) |e| return .{ .err = e };
    const target = if (protect_join_state)
        std.mem.concat(arena, u8, &.{ credential_ref, ":protect_join_state" }) catch return .{ .err = .unavailable }
    else
        credential_ref;
    return switch (withRequest(db, arena, .{
        .method_name = "delete",
        .request_id = request_id,
        .tenant_id = tenant_id,
        .dev_eui = dev_eui,
        .target = target,
        .app_key = null,
    }, deleteApply, .{ db, arena, protect_join_state, tenant_id, dev_eui, credential_ref })) {
        .ok => .{ .ok = {} },
        .err => |e| .{ .err = e },
    };
}

fn requireActiveInner(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, join_eui: Eui64, credential_ref: []const u8) Fault!Result(void, Error) {
    const active = try query.countRows(db,
        \\
        \\SELECT 1
        \\FROM join_credentials
        \\WHERE tenant_id = ? AND dev_eui = ? AND join_eui = ? AND credential_ref = ? AND state = 'active'
        \\
    , &.{ try tenantData(arena, tenant_id), try euiData(arena, dev_eui), try euiData(arena, join_eui), Db.text(credential_ref) });
    return if (active == 0) .{ .err = .credential_not_active } else .{ .ok = {} };
}

/// Admission check for joining. An absent or mismatched credential and a
/// prepared credential all return `credential_not_active`.
pub fn requireActive(db: *Db, arena: Allocator, tenant_id: TenantId, dev_eui: Eui64, join_eui: Eui64, credential_ref: []const u8) Result(void, Error) {
    return protectResult(void, requireActiveInner(db, arena, tenant_id, dev_eui, join_eui, credential_ref));
}

/// `tmst` is the unsigned 32-bit transmit counter. `station` retains the
/// uplink's opaque `xtime` and `rctx` with a five-second Join-Accept delay.
pub const Rx1Timing = union(enum) {
    tmst: i64,
    station: struct { xtime: i64, rctx: i64, rx_delay_s: i64 },
};

pub const Rx1Plan = struct {
    gateway_eui: Eui64,
    timing: Rx1Timing,
    frequency_hz: i64,
    data_rate: []const u8,
    coding_rate: ?[]const u8,
    power_dbm: i64,
    deadline_monotonic_ms: i64,
};

/// Tenant allocation inputs. `net_id` is the 24-bit identifier used in
/// session-key derivation and Join-Accept; DevAddr selection follows the
/// tenant allocator contract.
pub const Allocation = struct {
    net_id: i64,
    next_nwk_addr: i64,
    active_dev_addrs: []const DevAddr,
};

pub const JoinRequest = struct {
    tenant_id: TenantId,
    dev_eui: Eui64,
    join_eui: Eui64,
    credential_ref: []const u8,
    phy_payload: []const u8,
    rx1_plan: Rx1Plan,
    allocation: Allocation,
    correlation_id: []const u8,
};

pub const JoinAccepted = struct {
    phy_payload: []const u8,
    activation_id: []const u8,
    dev_addr: DevAddr,
    session_keys: crypto.Join.SessionKeys,
    handoff_id: []const u8,
    next_nwk_addr: i64,
    replayed: bool,
};

pub const JoinRejection = enum {
    malformed_join_request,
    identity_mismatch,
    inactive_credential,
    bad_mic,
    dev_nonce_not_increasing,
    join_nonce_exhausted,
    address_exhausted,
    deadline_passed,
};

pub const JoinError = union(enum) {
    rejected: JoinRejection,
    request_error: Error,
};

const Joined = Result(JoinAccepted, JoinError);

fn reject(reason: JoinRejection) Joined {
    return .{ .err = .{ .rejected = reason } };
}

fn invalidJoin(comptime field: []const u8, comptime reason: []const u8) JoinError {
    return .{ .request_error = invalidArg(field, reason) };
}

const Parsed = struct { dev_nonce: i64, mic: [4]u8 };

fn parseJoin(request: JoinRequest) Result(Parsed, JoinError) {
    const frame = request.phy_payload;
    const malformed: Result(Parsed, JoinError) = .{ .err = .{ .rejected = .malformed_join_request } };
    if (frame.len != 23 or frame[0] != 0) return malformed;
    const decoded = switch (codec.PhyPayload.decode(null, frame)) {
        .ok => |p| p,
        .err => return malformed,
    };
    const join = switch (decoded.payload) {
        .join_request => |j| j,
        else => return malformed,
    };
    const mic = decoded.mic orelse return malformed;
    if (join.join_eui == @as(u64, @bitCast(request.join_eui.toInt64())) and join.dev_eui == @as(u64, @bitCast(request.dev_eui.toInt64())))
        return .{ .ok = .{ .dev_nonce = join.dev_nonce, .mic = mic } };
    return .{ .err = .{ .rejected = .identity_mismatch } };
}

const key_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Key {
        return switch (Key.ofString(rows.columnBlob(0))) {
            .ok => |k| k,
            .err => corrupt(rows.db),
        };
    }
}{};

fn authenticate(db: *Db, arena: Allocator, request: JoinRequest, scope: [2]Data, mic: [4]u8) Fault!Result(Key, JoinError) {
    const keys = try query.collect(Key, arena, db,
        \\
        \\SELECT app_key FROM join_credentials
        \\WHERE tenant_id = ? AND dev_eui = ? AND join_eui = ? AND credential_ref = ? AND state = 'active'
        \\
    , &.{ scope[0], scope[1], try euiData(arena, request.join_eui), Db.text(request.credential_ref) }, key_reader);
    switch (keys.len) {
        0 => return .{ .err = .{ .rejected = .inactive_credential } },
        1 => {
            const expected = switch (crypto.Join.requestMic(&keys[0], request.phy_payload[0..19])) {
                .ok => |m| m,
                .err => return corrupt(db),
            };
            if (crypto.ctEqual(&expected, &mic)) return .{ .ok = keys[0] };
            return .{ .err = .{ .rejected = .bad_mic } };
        },
        else => return corrupt(db),
    }
}

fn derive(db: *Db, app_key: *const Key, join_nonce: i64, net_id: i64, dev_nonce: i64) error{Db}!crypto.Join.SessionKeys {
    return switch (crypto.Join.deriveSessionKeys(app_key, join_nonce, net_id, dev_nonce)) {
        .ok => |k| k,
        .err => corrupt(db),
    };
}

const ReplayReader = struct {
    db: *Db,
    app_key: *const Key,
    join_nonce: i64,
    dev_nonce: i64,

    pub fn read(self: ReplayReader, arena: Allocator, rows: *const Db.Rows) Fault!JoinAccepted {
        const net_id = rows.columnInt(5);
        return .{
            .handoff_id = try arena.dupe(u8, rows.columnText(0)),
            .activation_id = try arena.dupe(u8, rows.columnText(1)),
            .phy_payload = try arena.dupe(u8, rows.columnBlob(2)),
            .dev_addr = DevAddr.ofString(rows.columnText(3)) catch return corrupt(self.db),
            .next_nwk_addr = rows.columnInt(4),
            .session_keys = try derive(self.db, self.app_key, self.join_nonce, net_id, self.dev_nonce),
            .replayed = true,
        };
    }
};

/// Only the latest DevNonce can reach this lookup. Its JoinNonce is still
/// in device_join_state, so the original session keys can be rebuilt.
fn replay(db: *Db, arena: Allocator, request: JoinRequest, scope: [2]Data, app_key: *const Key, join_nonce: i64, dev_nonce: i64) Fault!Joined {
    const found = try query.collect(JoinAccepted, arena, db,
        \\
        \\SELECT id, activation_id, phy_payload, dev_addr, next_nwk_addr, net_id
        \\FROM join_accept_handoffs
        \\WHERE tenant_id = ? AND dev_eui = ? AND dev_nonce = ?
        \\  AND credential_ref = ? AND request_payload = ?
        \\
    , &.{ scope[0], scope[1], Db.int(dev_nonce), Db.text(request.credential_ref), query.blob(request.phy_payload) }, ReplayReader{ .db = db, .app_key = app_key, .join_nonce = join_nonce, .dev_nonce = dev_nonce });
    return switch (found.len) {
        0 => reject(.dev_nonce_not_increasing),
        1 => .{ .ok = found[0] },
        else => corrupt(db),
    };
}

const Membership = struct {
    addresses: []const DevAddr,

    pub fn isInUse(self: Membership, address: DevAddr) bool {
        for (self.addresses) |a| if (a.eql(address)) return true;
        return false;
    }
};

fn allocate(allocation: Allocation) Result(domain.DevAddrAlloc.Candidate, JoinError) {
    const addresses = allocation.active_dev_addrs;
    if (allocation.net_id < 0 or allocation.net_id > 0xff_ffff) return .{ .err = invalidJoin("allocation.net_id", "out_of_range") };
    // OCaml compares the list with its sort_uniq: any duplicate is malformed.
    var duplicate = false;
    for (addresses, 0..) |a, i| for (addresses[i + 1 ..]) |b| {
        if (a.eql(b)) duplicate = true;
    };
    if (addresses.len > 32 or duplicate) return .{ .err = invalidJoin("allocation.active_dev_addrs", "malformed") };
    return if (domain.DevAddrAlloc.allocate(allocation.next_nwk_addr, Membership{ .addresses = addresses })) |candidate|
        .{ .ok = candidate }
    else |e| switch (e) {
        error.SequenceOutOfRange => .{ .err = invalidJoin("allocation.next_nwk_addr", "out_of_range") },
        error.AddressExhausted => .{ .err = .{ .rejected = .address_exhausted } },
    };
}

fn validatePlan(plan: Rx1Plan) ?JoinError {
    const lora = for ([_][]const u8{ "SF7BW125", "SF8BW125", "SF9BW125", "SF10BW125", "SF11BW125", "SF12BW125", "SF7BW250" }) |rate| {
        if (std.mem.eql(u8, plan.data_rate, rate)) break true;
    } else false;
    const valid_rate = if (plan.coding_rate) |cr| blk: {
        for ([_][]const u8{ "4/5", "4/6", "4/7", "4/8" }) |allowed| if (std.mem.eql(u8, cr, allowed)) break :blk lora;
        break :blk false;
    } else std.mem.eql(u8, plan.data_rate, "50000");
    switch (plan.timing) {
        .tmst => |tmst| if (tmst < 0 or tmst > 0xffff_ffff) return invalidJoin("rx1_plan.concentrator_tmst", "out_of_range"),
        .station => |s| if (s.rx_delay_s != 5) return invalidJoin("rx1_plan.station_timing.rx_delay_s", "out_of_range"),
    }
    if (plan.frequency_hz < 863_000_000 or plan.frequency_hz > 870_000_000) return invalidJoin("rx1_plan.frequency_hz", "out_of_range");
    if (!valid_rate) return invalidJoin("rx1_plan", "invalid_rate");
    if (plan.power_dbm > 16) return invalidJoin("rx1_plan.power_dbm", "out_of_range");
    if (plan.deadline_monotonic_ms <= 0) return invalidJoin("rx1_plan.deadline_monotonic_ms", "out_of_range");
    return null;
}

fn acceptFrame(db: *Db, arena: Allocator, app_key: *const Key, join_nonce: i64, net_id: i64, dev_addr: DevAddr) Fault![]const u8 {
    var body: [12]u8 = @splat(0);
    std.mem.writeInt(u16, body[0..2], @intCast(join_nonce & 0xffff), .little);
    body[2] = @intCast((join_nonce >> 16) & 0xff);
    body[3] = @intCast(net_id & 0xff);
    body[4] = @intCast((net_id >> 8) & 0xff);
    body[5] = @intCast((net_id >> 16) & 0xff);
    std.mem.writeInt(i32, body[6..10], dev_addr.toInt32(), .little);
    body[11] = 1;
    const phy = switch (crypto.Join.encryptAccept(app_key, &body)) {
        .ok => |p| p,
        .err => return corrupt(db),
    };
    return arena.dupe(u8, phy.bytes());
}

fn persistJoin(db: *Db, arena: Allocator, boot_id: ?[]const u8, request: JoinRequest, scope: [2]Data, join_nonce: i64, dev_nonce: i64, response: JoinAccepted) Fault!void {
    const plan = request.rx1_plan;
    var tmst: Data = .null;
    var xtime: Data = .null;
    var rctx: Data = .null;
    var delay: Data = .null;
    switch (plan.timing) {
        .tmst => |t| tmst = Db.int(t),
        .station => |s| {
            xtime = Db.int(s.xtime);
            rctx = Db.int(s.rctx);
            delay = Db.int(s.rx_delay_s);
        },
    }
    const created_at = Db.int(Db.nowMs());
    try db.run(
        \\
        \\INSERT INTO device_join_state (tenant_id, dev_eui, join_nonce, last_dev_nonce)
        \\VALUES (?, ?, ?, ?)
        \\ON CONFLICT(tenant_id, dev_eui) DO UPDATE
        \\  SET join_nonce = excluded.join_nonce, last_dev_nonce = excluded.last_dev_nonce
        \\
    , &.{ scope[0], scope[1], Db.int(join_nonce), Db.int(dev_nonce) });
    try db.run(
        \\
        \\INSERT INTO used_dev_nonces (tenant_id, dev_eui, dev_nonce, used_at)
        \\VALUES (?, ?, ?, ?)
        \\
    , &.{ scope[0], scope[1], Db.int(dev_nonce), created_at });
    const addr = response.dev_addr.toString();
    try db.run(
        \\
        \\INSERT INTO join_accept_handoffs
        \\  (tenant_id, dev_eui, id, activation_id, gateway_eui, correlation_id,
        \\   phy_payload, concentrator_tmst, frequency_hz, data_rate, coding_rate,
        \\   power_dbm, deadline_monotonic_ms, created_at, credential_ref,
        \\   request_payload, dev_nonce, dev_addr, next_nwk_addr, boot_id, net_id,
        \\   station_xtime, station_rctx, rx_delay_s)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        \\
    , &.{
        scope[0],                             scope[1],
        Db.text(response.handoff_id),         Db.text(response.activation_id),
        try euiData(arena, plan.gateway_eui), Db.text(request.correlation_id),
        query.blob(response.phy_payload),     tmst,
        Db.int(plan.frequency_hz),            Db.text(plan.data_rate),
        Db.optText(plan.coding_rate),         Db.int(plan.power_dbm),
        Db.int(plan.deadline_monotonic_ms),   created_at,
        Db.text(request.credential_ref),      query.blob(request.phy_payload),
        Db.int(dev_nonce),                    Db.text(try arena.dupe(u8, &addr)),
        Db.int(response.next_nwk_addr),       Db.optText(boot_id),
        Db.int(request.allocation.net_id),    xtime,
        rctx,                                 delay,
    });
}

const Ids = struct { activation_id: []const u8, handoff_id: []const u8 };

const ids_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Ids {
        return .{ .activation_id = try arena.dupe(u8, rows.columnText(0)), .handoff_id = try arena.dupe(u8, rows.columnText(1)) };
    }
}{};

fn acceptJoin(db: *Db, arena: Allocator, boot_id: ?[]const u8, request: JoinRequest, scope: [2]Data, clock: Clock, app_key: *const Key, join_nonce: i64, dev_nonce: i64) Fault!Joined {
    if (validatePlan(request.rx1_plan)) |e| return .{ .err = e };
    if (!printable(request.correlation_id, 128)) return .{ .err = invalidJoin("correlation_id", "malformed") };
    const candidate = switch (allocate(request.allocation)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    if (try query.countRows(db, "SELECT 1 FROM join_accept_handoffs WHERE tenant_id = ? AND " ++
        "correlation_id = ?", &.{ scope[0], Db.text(request.correlation_id) }) != 0)
        return .{ .err = .{ .request_error = .{ .conflict = "correlation_id_reused" } } };
    const ids = try query.collect(Ids, arena, db, "SELECT CAST((random() & 4611686018427387903) + " ++
        "4611686018427387904 AS TEXT), lower(hex(randomblob(16)))", &.{}, ids_reader);
    if (ids.len != 1) return corrupt(db);
    const net_id = request.allocation.net_id;
    const response: JoinAccepted = .{
        .activation_id = ids[0].activation_id,
        .handoff_id = ids[0].handoff_id,
        .phy_payload = try acceptFrame(db, arena, app_key, join_nonce, net_id, candidate.dev_addr),
        .dev_addr = candidate.dev_addr,
        .session_keys = try derive(db, app_key, join_nonce, net_id, dev_nonce),
        .next_nwk_addr = candidate.next_sequence,
        .replayed = false,
    };
    if (clock.read() > request.rx1_plan.deadline_monotonic_ms) return reject(.deadline_passed);
    try persistJoin(db, arena, boot_id, request, scope, join_nonce, dev_nonce, response);
    return .{ .ok = response };
}

const JoinState = struct { join_nonce: i64, last_dev_nonce: ?i64 };

const join_state_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!JoinState {
        const last: ?i64 = switch (rows.columnData(1)) {
            .null => null,
            .int => |n| n,
            else => return corrupt(rows.db),
        };
        return .{ .join_nonce = rows.columnInt(0), .last_dev_nonce = last };
    }
}{};

fn handleJoinBody(db: *Db, arena: Allocator, boot_id: ?[]const u8, clock: Clock, request: JoinRequest, scope: [2]Data, parsed: Parsed) Fault!Joined {
    var app_key = switch (try authenticate(db, arena, request, scope, parsed.mic)) {
        .ok => |k| k,
        .err => |e| return .{ .err = e },
    };
    defer app_key.wipe();
    const gateway = request.rx1_plan.gateway_eui.toString();
    if (try query.countRows(db, "SELECT 1 FROM gateway_handoff_quiescence WHERE tenant_id = ? AND gateway_eui = ? AND created_at > ?", &.{ scope[0], Db.text(&gateway), Db.int(Db.nowMs() - gateway_quiescence_lease_ms) }) != 0) {
        return .{ .err = .{ .request_error = .unavailable } };
    }
    const states = try query.collect(JoinState, arena, db, "SELECT join_nonce, last_dev_nonce FROM device_join_state " ++
        "WHERE tenant_id = ? AND dev_eui = ?", &scope, join_state_reader);
    const state: JoinState = switch (states.len) {
        0 => .{ .join_nonce = 0, .last_dev_nonce = null },
        1 => states[0],
        else => return corrupt(db),
    };
    if (state.last_dev_nonce) |last| {
        if (parsed.dev_nonce == last) return replay(db, arena, request, scope, &app_key, state.join_nonce, parsed.dev_nonce);
        if (parsed.dev_nonce < last) return reject(.dev_nonce_not_increasing);
    }
    if (state.join_nonce == 0xff_ffff) return reject(.join_nonce_exhausted);
    return acceptJoin(db, arena, boot_id, request, scope, clock, &app_key, state.join_nonce + 1, parsed.dev_nonce);
}

/// Authenticate and commit a LoRaWAN 1.0.4 join and its RX1 handoff. A
/// retry of the last authenticated PHYPayload under the same credential
/// returns the original response. `boot_id` makes the handoff eligible for
/// replay during the current host boot. Session keys are internal.
pub fn handleJoinRequest(db: *Db, arena: Allocator, boot_id: ?[]const u8, clock: Clock, request: JoinRequest) Joined {
    const parsed = switch (parseJoin(request)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    if (refValid(request.credential_ref)) |e| return .{ .err = .{ .request_error = e } };
    const scope = [2]Data{
        tenantData(arena, request.tenant_id) catch return .{ .err = .{ .request_error = .unavailable } },
        euiData(arena, request.dev_eui) catch return .{ .err = .{ .request_error = .unavailable } },
    };
    return query.inTx(db, Joined, handleJoinBody, .{ db, arena, boot_id, clock, request, scope, parsed }) catch
        .{ .err = .{ .request_error = .unavailable } };
}

pub const PendingStatus = enum { planned, submitted };

pub const PendingHandoff = struct {
    handoff_id: []const u8,
    tenant_id: []const u8,
    dev_eui: []const u8,
    activation_id: []const u8,
    correlation_id: []const u8,
    phy_payload: []const u8,
    rx1_plan: Rx1Plan,
    status: PendingStatus,
};

/// A gateway deletion lease plus every retained Join-Accept handoff for that
/// gateway. The lease blocks new matching handoffs until released.
pub const GatewayHandoffQuiescence = struct {
    token: []const u8,
    retained_ids: []const []const u8,
};

/// Stale gateway leases are reclaimed after process loss. GatewayService
/// operations are short storage jobs; callers must finish or release well
/// inside this bound.
const gateway_quiescence_lease_ms: i64 = 10 * 60 * 1000;

const GatewayQuiescenceArgs = struct { tenant: TenantId, gateway: Eui64 };

fn beginGatewayQuiescenceBody(db: *Db, arena: Allocator, args: GatewayQuiescenceArgs) Fault!Result(GatewayHandoffQuiescence, Error) {
    const tenant_text = args.tenant.toString();
    const gateway_text = args.gateway.toString();
    try db.run("DELETE FROM gateway_handoff_quiescence WHERE tenant_id = ? AND gateway_eui = ? AND created_at <= ?", &.{ Db.text(tenant_text), Db.text(&gateway_text), Db.int(Db.nowMs() - gateway_quiescence_lease_ms) });
    const generated = try query.collect([]const u8, arena, db, "SELECT lower(hex(randomblob(16)))", &.{}, query.text_reader);
    if (generated.len != 1) return corrupt(db);
    const token = generated[0];
    try db.run("INSERT INTO gateway_handoff_quiescence (tenant_id, gateway_eui, token, created_at) VALUES (?, ?, ?, ?)", &.{ Db.text(tenant_text), Db.text(&gateway_text), Db.text(token), Db.int(Db.nowMs()) });
    const ids = try query.collect([]const u8, arena, db,
        \\SELECT id FROM join_accept_handoffs
        \\WHERE tenant_id = ? AND gateway_eui = ?
        \\ORDER BY id LIMIT 20
    , &.{ Db.text(tenant_text), Db.text(&gateway_text) }, query.text_reader);
    return .{ .ok = .{ .token = token, .retained_ids = ids } };
}

/// Atomically blocks new handoffs for a tenant/gateway and snapshots retained
/// IDs. Keep this lease until the corresponding gateway delete has finished.
pub fn beginGatewayHandoffQuiescence(db: *Db, arena: Allocator, tenant_id: TenantId, gateway: Eui64) Result(GatewayHandoffQuiescence, Error) {
    return query.inTx(db, Result(GatewayHandoffQuiescence, Error), beginGatewayQuiescenceBody, .{ db, arena, GatewayQuiescenceArgs{ .tenant = tenant_id, .gateway = gateway } }) catch .{ .err = .unavailable };
}

/// Release a previously acquired gateway deletion lease. A stale token is a
/// no-op so retries after a lost reply are safe.
pub fn endGatewayHandoffQuiescence(db: *Db, tenant_id: TenantId, gateway: Eui64, token: []const u8) Result(void, Error) {
    const tenant_text = tenant_id.toString();
    const gateway_text = gateway.toString();
    db.run("DELETE FROM gateway_handoff_quiescence WHERE tenant_id = ? AND gateway_eui = ? AND token = ?", &.{ Db.text(tenant_text), Db.text(&gateway_text), Db.text(token) }) catch return .{ .err = .unavailable };
    return .{ .ok = {} };
}

pub const HandoffStatus = union(enum) {
    pending: PendingStatus,
    accepted,
    rejected,
    timeout,
};

pub const HandoffOutcome = enum { submit, accept, reject, time_out };

fn readHandoffStatus(db: *Db, text: []const u8) error{Db}!HandoffStatus {
    const eq = std.mem.eql;
    if (eq(u8, text, "planned")) return .{ .pending = .planned };
    if (eq(u8, text, "submitted")) return .{ .pending = .submitted };
    if (eq(u8, text, "accepted")) return .accepted;
    if (eq(u8, text, "rejected")) return .rejected;
    if (eq(u8, text, "timeout")) return .timeout;
    return corrupt(db);
}

const Transition = struct { stored: []const u8, status: HandoffStatus };

fn transition(status: HandoffStatus, outcome: HandoffOutcome) ?Transition {
    return switch (status) {
        .pending => |p| switch (outcome) {
            .submit => if (p == .planned) .{ .stored = "submitted", .status = .{ .pending = .submitted } } else null,
            .accept => if (p == .submitted) .{ .stored = "accepted", .status = .accepted } else null,
            .reject => .{ .stored = "rejected", .status = .rejected },
            .time_out => .{ .stored = "timeout", .status = .timeout },
        },
        .accepted, .rejected, .timeout => null,
    };
}

/// The transmit deadline precedes RX1 by the handoff guard. Subtract the
/// guard and correlation lifetime from now to avoid overflowing a deadline.
const ack_grace_ms: i64 = 5_000 + @divTrunc(domain.Rx1Plan.default_guard_ns, 1_000_000);

fn expire(db: *Db, boot_id: []const u8, now_monotonic_ms: i64, completed_at: i64, keys: ?[2]Data) Fault!void {
    const base =
        \\
        \\UPDATE join_accept_handoffs SET status = 'timeout', completed_at = ?
        \\WHERE status IN ('planned', 'submitted')
        \\  AND (boot_id IS NOT ?
        \\       OR (status = 'planned' AND deadline_monotonic_ms <= ?)
        \\       OR (status = 'submitted' AND deadline_monotonic_ms <= ?))
        \\
    ;
    const args = [_]Data{ Db.int(completed_at), Db.text(boot_id), Db.int(now_monotonic_ms), Db.int(now_monotonic_ms -% ack_grace_ms) };
    if (keys) |k| {
        try db.run(base ++ " AND tenant_id = ? AND id = ?", &(args ++ k));
    } else {
        try db.run(base, &args);
    }
}

/// Time out pending handoffs from past boots and those whose transmit
/// (planned) or TX_ACK correlation (submitted) deadline has elapsed.
pub fn expireHandoffs(db: *Db, boot_id: []const u8, now_monotonic_ms: i64) Result(void, Error) {
    expire(db, boot_id, now_monotonic_ms, Db.nowMs(), null) catch return .{ .err = .unavailable };
    return .{ .ok = {} };
}

pub const Recorded = struct { status: HandoffStatus, applied: bool };

const status_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!HandoffStatus {
        return readHandoffStatus(rows.db, rows.columnText(0));
    }
}{};

fn recordBody(db: *Db, arena: Allocator, boot_id: []const u8, clock: Clock, keys: [2]Data, outcome: HandoffOutcome, tx_ack_code: ?[]const u8) Fault!Result(Recorded, Error) {
    const now = Db.nowMs();
    try expire(db, boot_id, clock.read(), now, keys);
    const statuses = try query.collect(HandoffStatus, arena, db, "SELECT status FROM join_accept_handoffs WHERE tenant_id = " ++
        "? AND id = ?", &keys, status_reader);
    switch (statuses.len) {
        0 => return .{ .err = .not_found },
        1 => {},
        else => return corrupt(db),
    }
    const status = statuses[0];
    const next = transition(status, outcome) orelse return .{ .ok = .{ .status = status, .applied = false } };
    try db.run(
        \\
        \\UPDATE join_accept_handoffs
        \\SET status = ?1,
        \\    submitted_at = CASE WHEN ?1 = 'submitted' THEN ?2 ELSE submitted_at END,
        \\    completed_at = CASE WHEN ?1 = 'submitted' THEN NULL ELSE ?2 END,
        \\    tx_ack_code = ?3
        \\WHERE tenant_id = ?4 AND id = ?5
        \\
    , &.{ Db.text(next.stored), Db.int(now), Db.optText(tx_ack_code), keys[0], keys[1] });
    return .{ .ok = .{ .status = next.status, .applied = true } };
}

/// Atomically expire the addressed handoff if due and apply an eligible
/// outcome. Returns the stored status and whether the reported outcome was
/// applied.
pub fn recordHandoffOutcome(db: *Db, arena: Allocator, boot_id: []const u8, clock: Clock, tenant_id: TenantId, handoff_id: []const u8, outcome: HandoffOutcome, tx_ack_code: ?[]const u8) Result(Recorded, Error) {
    _ = Slug.ofString(handoff_id) catch return .{ .err = invalidArg("outcome.handoff_id", "malformed") };
    if (tx_ack_code != null and (outcome == .submit or outcome == .time_out))
        return .{ .err = invalidArg("outcome.tx_ack_code", "unexpected") };
    const keys = [2]Data{ tenantData(arena, tenant_id) catch return .{ .err = .unavailable }, Db.text(handoff_id) };
    return protectResult(Recorded, query.inTx(db, Result(Recorded, Error), recordBody, .{ db, arena, boot_id, clock, keys, outcome, tx_ack_code }));
}

/// Count planned and submitted handoffs across all tenants.
pub fn pendingCount(db: *Db) Result(i64, Error) {
    var rows = db.query("SELECT count(*) FROM join_accept_handoffs WHERE status IN " ++
        "('planned', 'submitted')", &.{}) catch return .{ .err = .unavailable };
    defer rows.deinit();
    const has = rows.next() catch return .{ .err = .unavailable };
    if (!has) return .{ .err = .unavailable };
    return .{ .ok = rows.columnInt(0) };
}

pub const Page = struct { handoffs: []const PendingHandoff, next_cursor: ?[]const u8 };

const pending_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!PendingHandoff {
        const db = rows.db;
        const text = struct {
            fn f(a: Allocator, r: *const Db.Rows, i: usize) Allocator.Error![]const u8 {
                return a.dupe(u8, r.columnText(i));
            }
        }.f;
        const c7 = rows.columnData(7);
        const c14 = rows.columnData(14);
        const c15 = rows.columnData(15);
        const c16 = rows.columnData(16);
        const timing: Rx1Timing = if (c7 == .int and c14 == .null and c15 == .null and c16 == .null)
            .{ .tmst = c7.int }
        else if (c7 == .null and c14 == .int and c15 == .int and c16 == .int)
            .{ .station = .{ .xtime = c14.int, .rctx = c15.int, .rx_delay_s = c16.int } }
        else
            return corrupt(db);
        const coding_rate: ?[]const u8 = switch (rows.columnData(10)) {
            .null => null,
            .text => |rate| try arena.dupe(u8, rate),
            else => return corrupt(db),
        };
        const status_text = rows.columnText(13);
        const status: PendingStatus = if (std.mem.eql(u8, status_text, "planned"))
            .planned
        else if (std.mem.eql(u8, status_text, "submitted"))
            .submitted
        else
            return corrupt(db);
        return .{
            .handoff_id = try text(arena, rows, 0),
            .tenant_id = try text(arena, rows, 1),
            .dev_eui = try text(arena, rows, 2),
            .activation_id = try text(arena, rows, 3),
            .correlation_id = try text(arena, rows, 4),
            .phy_payload = try arena.dupe(u8, rows.columnBlob(5)),
            .rx1_plan = .{
                .gateway_eui = Eui64.ofString(rows.columnText(6)) catch return corrupt(db),
                .timing = timing,
                .frequency_hz = rows.columnInt(8),
                .data_rate = try text(arena, rows, 9),
                .coding_rate = coding_rate,
                .power_dbm = rows.columnInt(11),
                .deadline_monotonic_ms = rows.columnInt(12),
            },
            .status = status,
        };
    }
}{};

fn sign(arena: Allocator, key: *const Key, boot_id: []const u8, position: []const u8) Allocator.Error![]const u8 {
    const message = try std.mem.concat(arena, u8, &.{ boot_id, ":", position });
    const mac = crypto.Cmac.mac(key, message);
    const hex = std.fmt.bytesToHex(mac, .lower);
    return arena.dupe(u8, &hex);
}

const Start = struct { deadline: i64, id: []const u8, tenant_id: []const u8 };

fn listBody(db: *Db, arena: Allocator, boot_id: []const u8, now_monotonic_ms: i64, limit: i64, cursor: ?[]const u8) Fault!Result(Page, Error) {
    const keys = try query.collect([]const u8, arena, db, "SELECT key FROM handoff_cursor_key", &.{}, query.blob_reader);
    if (keys.len != 1) return corrupt(db);
    const key = switch (Key.ofString(keys[0])) {
        .ok => |k| k,
        .err => return corrupt(db),
    };
    const invalid_cursor: Result(Page, Error) = .{ .err = invalidArg("page.cursor", "malformed") };
    const start: Start = if (cursor) |token| blk: {
        var parts: [4][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, token, ':');
        while (it.next()) |part| : (count += 1) {
            if (count == 4) return invalid_cursor;
            parts[count] = part;
        }
        if (count != 4) return invalid_cursor;
        const position = try std.mem.concat(arena, u8, &.{ parts[0], ":", parts[1], ":", parts[2] });
        if (!crypto.ctEqual(parts[3], try sign(arena, &key, boot_id, position))) return invalid_cursor;
        const deadline = @import("compat").parse.int64OfString(parts[0]) orelse return invalid_cursor;
        break :blk .{ .deadline = deadline, .id = parts[1], .tenant_id = parts[2] };
    } else .{ .deadline = 0, .id = "", .tenant_id = "" };
    const rows = try query.collect(PendingHandoff, arena, db,
        \\
        \\SELECT id, tenant_id, dev_eui, activation_id, correlation_id, phy_payload,
        \\       gateway_eui, concentrator_tmst, frequency_hz, data_rate, coding_rate,
        \\       power_dbm, deadline_monotonic_ms, status, station_xtime, station_rctx, rx_delay_s
        \\FROM join_accept_handoffs
        \\WHERE boot_id = ? AND deadline_monotonic_ms > ?
        \\  AND (deadline_monotonic_ms, id, tenant_id) > (?, ?, ?)
        \\  AND status IN ('planned', 'submitted')
        \\ORDER BY deadline_monotonic_ms, id, tenant_id
        \\LIMIT ?
        \\
    , &.{ Db.text(boot_id), Db.int(now_monotonic_ms), Db.int(start.deadline), Db.text(start.id), Db.text(start.tenant_id), Db.int(limit + 1) }, pending_reader);
    const n: usize = @intCast(limit);
    if (rows.len <= n) return .{ .ok = .{ .handoffs = rows, .next_cursor = null } };
    const page = rows[0..n];
    const last = page[n - 1];
    const position = try std.fmt.allocPrint(arena, "{d}:{s}:{s}", .{ last.rx1_plan.deadline_monotonic_ms, last.handoff_id, last.tenant_id });
    const next = try std.mem.concat(arena, u8, &.{ position, ":", try sign(arena, &key, boot_id, position) });
    return .{ .ok = .{ .handoffs = page, .next_cursor = next } };
}

/// List one page of unexpired handoffs from the current boot across all
/// tenants. A `limit` outside 1..100 is an invalid argument.
pub fn listPending(db: *Db, arena: Allocator, boot_id: []const u8, now_monotonic_ms: i64, limit: i64, cursor: ?[]const u8) Result(Page, Error) {
    if (limit < 1 or limit > 100) return .{ .err = invalidArg("page.limit", "out_of_range") };
    return protectResult(Page, listBody(db, arena, boot_id, now_monotonic_ms, limit, cursor));
}

// PORT STATUS
// source: lib/lns_join/commissioning.ml (+ .mli)
// todos: 0    confidence: medium
// note: `now_monotonic_ms` closure → `Clock`; `?protect_join_state`/`?boot_id`
//       → explicit parameters; every function takes a result arena

// Port of `test/lns_join/commissioning_test.ml`.
const testing = std.testing;
const test_Db = @import("../../../lib/db/lns_storage.zig").Db;
const support = @import("test/support.zig");
const check = support.check;
const ok = support.ok;
const isErr = support.isErr;
const isCredential = support.isCredential;
const test_tenant_id = domain.TenantId.ofString("tenant-a") catch unreachable;
const other_tenant = domain.TenantId.ofString("tenant-b") catch unreachable;
const test_dev_eui = domain.Eui64.ofInt64(1);
const test_join_eui = domain.Eui64.ofInt64(2);

const test_app_key: [16]u8 = @splat(0x12);

const requireActiveFn = requireActive;

const Ops = struct {
    arena: Allocator,
    db: *test_Db,

    fn prepare(self: Ops, request_id: []const u8) @import("compat").Result(Credential, Error) {
        return prepareCredential(self.db, self.arena, request_id, test_tenant_id, test_dev_eui, test_join_eui, &test_app_key);
    }

    fn activate(self: Ops, request_id: []const u8, credential_ref: []const u8) @import("compat").Result(Credential, Error) {
        return activateCredential(self.db, self.arena, request_id, test_tenant_id, test_dev_eui, credential_ref);
    }

    fn delete(self: Ops, request_id: []const u8, credential_ref: []const u8) @import("compat").Result(void, Error) {
        return deleteCredential(self.db, self.arena, false, request_id, test_tenant_id, test_dev_eui, credential_ref);
    }

    fn requireActive(self: Ops, credential_ref: []const u8) @import("compat").Result(void, Error) {
        return requireActiveFn(self.db, self.arena, test_tenant_id, test_dev_eui, test_join_eui, credential_ref);
    }
};

test "lns_join commissioning: credential lifecycle" {
    var tmp: support.TempPath = .{};
    try tmp.init("commissioning");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var prepared: Credential = undefined;
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        prepared = try ok("prepare", o.prepare("commission"));
        const credential_ref = prepared.credential_ref;
        try check("prepared state", prepared.state == .prepared);
        try check("prepared credential cannot join", isErr(o.requireActive(credential_ref), .credential_not_active));
        try check("another request cannot replace a credential", isErr(o.prepare("other"), .{ .conflict = "already_exists" }));
        const changed_key: [16]u8 = @splat(0x13);
        try check("changed key cannot reuse prepare ID", isErr(prepareCredential(&db, arena, "commission", test_tenant_id, test_dev_eui, test_join_eui, &changed_key), .{ .conflict = "request_id_reused" }));
        try check("foreign tenant sees reference as absent", isErr(activateCredential(&db, arena, "commission", other_tenant, test_dev_eui, credential_ref), .not_found));
        try check("same tenant wrong device conflicts", isErr(activateCredential(&db, arena, "commission", test_tenant_id, test_join_eui, credential_ref), .{ .conflict = "credential_mismatch" }));
    }
    const credential_ref = prepared.credential_ref;
    var active: Credential = undefined;
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        try check("prepare retry across reopen", isCredential(o.prepare("commission"), prepared));
        active = try ok("activate", o.activate("commission", credential_ref));
        try check("active state", active.state == .active);
        try check("active credential passes admission", o.requireActive(credential_ref) == .ok);
        try check("wrong JoinEUI fails admission", isErr(requireActive(&db, arena, test_tenant_id, test_dev_eui, test_dev_eui, credential_ref), .credential_not_active));
        try check("activate retry retains original result", isCredential(o.activate("commission", credential_ref), active));
        try check("fresh activation request retains original timestamp", isCredential(o.activate("repeat", credential_ref), active));
        try check("prepare retry retains prepared snapshot", isCredential(o.prepare("commission"), prepared));
    }
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        try ok("delete active credential", o.delete("commission", credential_ref));
        try check("deleted credential cannot join", isErr(o.requireActive(credential_ref), .credential_not_active));
        try check("new delete request sees absent credential", isErr(o.delete("absent", credential_ref), .not_found));
    }
    var db = try support.openDb(tmp.path);
    defer db.close();
    const o: Ops = .{ .arena = arena, .db = &db };
    try check("activation replay survives deletion", isCredential(o.activate("commission", credential_ref), active));
    try check("prepare replay survives deletion", isCredential(o.prepare("commission"), prepared));
    const replacement = try ok("recommission", o.prepare("new"));
    try check("new commissioning generates fresh opaque reference", !std.mem.eql(u8, credential_ref, replacement.credential_ref));
    try check("delete replay survives reopen and recommissioning", o.delete("commission", credential_ref) == .ok);
    try check("changed reference cannot reuse delete ID", isErr(o.delete("commission", replacement.credential_ref), .{ .conflict = "request_id_reused" }));
    try ok("delete prepared credential", o.delete("cleanup", replacement.credential_ref));
}

test "lns_join commissioning: deletion guard" {
    var tmp: support.TempPath = .{};
    try tmp.init("commissioning");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var credential_ref: []const u8 = undefined;
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        credential_ref = (try ok("prepare", o.prepare("prepare"))).credential_ref;
        _ = try ok("activate", o.activate("activate", credential_ref));
    }
    const tenant = test_Db.text("tenant-a");
    const device = test_Db.text("0000000000000001");
    {
        var db = try support.openSql(tmp.path);
        defer db.close();
        try db.run(
            \\
            \\INSERT INTO device_join_state
            \\  (tenant_id, dev_eui, join_nonce, last_dev_nonce)
            \\VALUES (?, ?, 1, 7)
            \\
        , &.{ tenant, device });
        try db.run(
            \\
            \\INSERT INTO used_dev_nonces
            \\  (tenant_id, dev_eui, dev_nonce, used_at)
            \\VALUES (?, ?, 7, 1)
            \\
        , &.{ tenant, device });
        const Handoff = struct { test_Db.Data, []const u8, []const u8 };
        for ([_]Handoff{
            .{ tenant, "b", "planned" },
            .{ tenant, "a", "submitted" },
            .{ test_Db.text("tenant-b"), "foreign", "planned" },
        }) |h| try db.run(
            \\
            \\INSERT INTO join_accept_handoffs
            \\  (tenant_id, id, dev_eui, activation_id, gateway_eui, correlation_id, phy_payload, concentrator_tmst, frequency_hz, data_rate, power_dbm, deadline_monotonic_ms, status, created_at)
            \\VALUES (?, ?, ?, 'activation', '0000000000000003', ?, X'20', 0, 868100000, 'SF7BW125', 16, 1, ?, 1)
            \\
        , &.{ h[0], test_Db.text(h[1]), device, test_Db.text(h[1]), test_Db.text(h[2]) });
    }
    const ids = [_][]const u8{ "a", "b" };
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        try check("planned and submitted handoffs block deletion in ID order", isErr(o.delete("delete", credential_ref), .{ .resource_in_use = &ids }));
        try check("blocked deletion leaves active credential intact", o.requireActive(credential_ref) == .ok);
    }
    {
        var db = try support.openSql(tmp.path);
        defer db.close();
        try db.run("UPDATE join_accept_handoffs SET status = 'timeout' WHERE tenant_id = ?", &.{tenant});
    }
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        try check("terminal handoffs still block device deletion", isErr(deleteCredential(&db, arena, true, "device-delete", test_tenant_id, test_dev_eui, credential_ref), .{ .resource_in_use = &ids }));
    }
    {
        var db = try support.openSql(tmp.path);
        defer db.close();
        try db.run("DELETE FROM join_accept_handoffs WHERE tenant_id = ?", &.{tenant});
    }
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        try check("retained nonces block device deletion after handoff retention", isErr(deleteCredential(&db, arena, true, "device-delete", test_tenant_id, test_dev_eui, credential_ref), .consumed_dev_nonces));
        try check("nonce guard keeps credential active", o.requireActive(credential_ref) == .ok);
        try ok("delete once handoffs are terminal", o.delete("delete", credential_ref));
    }
    var db = try support.openSql(tmp.path);
    defer db.close();
    var state = try db.query(
        \\
        \\SELECT join_nonce, last_dev_nonce
        \\FROM device_join_state
        \\WHERE tenant_id = ? AND dev_eui = ?
        \\
    , &.{ tenant, device });
    defer state.deinit();
    try check("deletion preserves nonce state", try state.next() and state.columnInt(0) == 1 and state.columnInt(1) == 7 and !try state.next());
    var used = try db.query("SELECT dev_nonce\nFROM used_dev_nonces\nWHERE tenant_id = ? AND dev_eui = ?", &.{ tenant, device });
    defer used.deinit();
    try check("deletion preserves used nonces", try used.next() and used.columnInt(0) == 7 and !try used.next());
}

// PORT STATUS
// source: test/lns_join/commissioning_test.ml
// todos: 0    confidence: high
