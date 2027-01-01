//! Tenant-scoped configuration repositories (OCaml
//! `lib/lns_store/management.ml`). Run writes on the storage writer. Each
//! write owns its transaction.
//!
//! Port shape:
//! - The OCaml `Make (Table)` functor is `Repo(Key, Row, spec)`; tables are
//!   comptime specs, and SQL that depends only on the spec is built at
//!   comptime.
//! - Every function takes an `arena`. Results, cursors, row text and
//!   snapshot values live in it, and so do the SQL parameters bound while
//!   a statement runs.
//! - OCaml raised `Db_error` inside `protect`. Bodies here return
//!   `Fault!Result(T, Error)`; `protectResult` maps a fault to a typed error
//!   with the OCaml classification of SQLite messages.
//! - `Storage.Db.tx` commits whenever the body returns, `Error` results
//!   included, and rolls back on a fault: `inTx`.
//! - Receipts are Yojson-compatible JSON (`compat/yojson.zig`), so a
//!   receipt written by either build replays in the other (D3).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Data = Db.Data;
const Result = @import("compat").Result;
const yojson = @import("compat").yojson;
const wiretype = @import("../../../lib/wiretype.zig");
const domain = @import("../domain.zig");
const TenantId = domain.TenantId;
const ResourceId = domain.ResourceId;
const Revision = domain.Revision;
const CorrelationId = domain.CorrelationId;
const ActivationId = domain.ActivationId;
const Eui64 = domain.Eui64;
const DevAddr = domain.DevAddr;
const PayloadSchemaRef = domain.PayloadSchemaRef;
const PayloadBindingKey = domain.PayloadBinding;
const rows_mod = @import("rows.zig");
const payload_refs = @import("payload_refs.zig");
const common = @import("common.zig");
const storageFail = common.storageFail;
const collect = common.collect;
const inTx = common.inTx;
const jsonString = common.jsonString;
const euiText = common.euiText;
const decimal = common.decimal;

pub const Error = union(enum) {
    not_found,
    conflict: struct { current_revision: Revision },
    already_exists,
    resource_in_use,
    idempotency_key_reused,
    invalid_input,
    unavailable,
};

/// Authenticated actor, request identifiers and server Unix time in
/// milliseconds.
pub const Context = struct {
    key_id: ResourceId,
    request_id: []const u8,
    correlation_id: CorrelationId,
    now_ms: i64,
};

/// The caller supplies a 32-byte digest of the canonical request, excluding
/// generated resource identifiers. Keys are scoped to tenant and create
/// method. Replays within 24 hours return the original receipt even if the
/// row changed.
pub const Idempotency = struct { key: []const u8, fingerprint: []const u8 };

pub const CreationSnapshot = struct { table: []const u8, values: []const Data };

pub fn Created(comptime Id: type) type {
    return struct {
        id: Id,
        revision: Revision,
        snapshot: ?CreationSnapshot,
    };
}

pub fn Page(comptime Row: type) type {
    return struct { items: []const Row, next_cursor: ?[]const u8 };
}

/// Lists use forward keyset pagination in identifier order (default 50,
/// range 1–100). Cursors are opaque and scoped to the tenant and
/// repository. Inserts at or before the cursor never shift the next page;
/// inserts after it may appear.
pub const ListOptions = struct { limit: i64 = 50, cursor: ?[]const u8 = null };

/// A body's failure: `error.Db` (the typed failure is in `Db.failure`) or
/// allocation. `protectResult` turns both into a typed error.
const Fault = Db.Fail || Allocator.Error;

// ---------------------------------------------------------------------------
// Values and helpers.

fn tenantValue(arena: Allocator, tenant: TenantId) Allocator.Error!Data {
    return Db.text(try arena.dupe(u8, tenant.toString()));
}

fn resource(arena: Allocator, id: ResourceId) Allocator.Error!Data {
    return Db.text(try arena.dupe(u8, id.toString()));
}

fn eui(arena: Allocator, id: Eui64) Allocator.Error!Data {
    return Db.text(try euiText(arena, id));
}

fn boolValue(b: bool) Data {
    return Db.int(@intFromBool(b));
}

fn optional(comptime T: type, value: ?T, comptime encode: fn (T) Data) Data {
    return if (value) |v| encode(v) else .null;
}

fn real(f: f64) Data {
    return .{ .float = f };
}

fn int64(n: i64) Data {
    return Db.int(n);
}

fn blob(s: []const u8) Data {
    return .{ .blob = s };
}

fn optResource(arena: Allocator, id: ?ResourceId) Allocator.Error!Data {
    return if (id) |v| resource(arena, v) else .null;
}

fn revisionValue(r: Revision) Data {
    return Db.int(r.toInt64());
}

fn revisionText(arena: Allocator, r: Revision) Allocator.Error![]const u8 {
    var buf: [19]u8 = undefined;
    return arena.dupe(u8, r.toString(&buf));
}

/// OCaml `checked`: a persisted value that does not decode is a storage
/// failure.
fn checked(db: *Db, comptime T: type, decoded: Result(T, rows_mod.Error)) error{Db}!T {
    return switch (decoded) {
        .ok => |v| v,
        .err => storageFail(db, "invalid persisted management value"),
    };
}

fn revision(db: *Db, value: i64) error{Db}!Revision {
    return Revision.ofInt64(value) catch storageFail(db, "invalid persisted management value");
}

const first_revision = Revision.ofInt64(1) catch unreachable;

fn one(comptime T: type, items: []const T) Result(T, Error) {
    return switch (items.len) {
        0 => .{ .err = .not_found },
        1 => .{ .ok = items[0] },
        else => .{ .err = .unavailable },
    };
}

fn startsWith(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

/// OCaml `protect_result`: constraint failures become typed errors.
fn protectResult(db: *Db, comptime T: type, deleting: bool, result: Fault!Result(T, Error)) Result(T, Error) {
    if (result) |value| return value else |e| {
        const failure: Db.Error = if (e == error.Db)
            db.failure orelse Db.Error.storageText("")
        else
            Db.Error.storageText(@errorName(e));
        const message = switch (failure) {
            .storage => |m| m.slice(),
            .not_found, .conflict => return .{ .err = .unavailable },
        };
        if (std.mem.eql(u8, message, "CONSTRAINT: FOREIGN KEY constraint failed"))
            return .{ .err = if (deleting) .resource_in_use else .not_found };
        if (startsWith(message, "CONSTRAINT: UNIQUE constraint failed:"))
            return .{ .err = .already_exists };
        if (startsWith(message, "CONSTRAINT: CHECK constraint failed:") or
            startsWith(message, "CONSTRAINT: NOT NULL constraint failed:"))
            return .{ .err = .invalid_input };
        return .{ .err = .unavailable };
    }
}

const sql_time = "strftime('%Y-%m-%d %H:%M:%f', ? / 1000.0, 'unixepoch')";

fn audit(db: *Db, arena: Allocator, tenant: TenantId, context: Context, action: []const u8, table: []const u8, id: []const u8, rev: Revision, fields: []const []const u8) Fault!void {
    const names = try arena.alloc(yojson.Value, fields.len);
    for (names, fields) |*n, f| n.* = .{ .string = f };
    const members = [_]yojson.Value.Member{.{ .key = "fields", .value = .{ .list = names } }};
    const detail = try jsonString(db, arena, .{ .assoc = &members });
    const args = [_]Data{
        try tenantValue(arena, tenant),
        try resource(arena, context.key_id),
        Db.text(action),
        Db.text(table),
        Db.text(id),
        revisionValue(rev),
        Db.text(context.request_id),
        Db.text(detail),
        int64(context.now_ms),
    };
    try db.run("INSERT INTO audit_events (id, tenant_id, actor_type, actor_id, action, " ++
        "resource_type, resource_id, resource_revision, correlation_id, result, " ++
        "detail_json, created_at) VALUES (lower(hex(randomblob(16))), ?, " ++
        "'api_key', ?, ?, ?, ?, ?, ?, 'success', ?, " ++ sql_time ++ ")", &args);
}

fn printable(value: []const u8) bool {
    if (value.len < 1 or value.len > 128) return false;
    for (value) |c| if (c < '!' or c > '~') return false;
    return true;
}

fn validateContext(context: Context) ?Error {
    if (printable(context.request_id) and context.now_ms >= 0 and context.now_ms <= 253402300799999) return null;
    return .invalid_input;
}

const replay_window_ms: i64 = 86_400_000;

fn purgeExpired(db: *Db, arena: Allocator, tenant: TenantId, context: Context) Fault!void {
    const args = [_]Data{ try tenantValue(arena, tenant), int64(context.now_ms -% replay_window_ms) };
    try db.run("DELETE FROM command_results WHERE tenant_id = ? AND idempotency_key IS " ++
        "NOT NULL AND committed_at <= " ++ sql_time, &args);
}

const StoredReceipt = struct { fingerprint: []const u8, result: []const u8 };

const stored_receipt_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!StoredReceipt {
        return .{
            .fingerprint = try arena.dupe(u8, rows.columnBlob(0)),
            .result = try arena.dupe(u8, rows.columnText(1)),
        };
    }
}{};

/// OCaml `idempotent`. `codec` has `encode(db, arena, T) Fault!yojson.Value`
/// and `decode(db, arena, yojson.Value) Fault!T`; `create` is called with
/// `create_args` when the key is new.
fn idempotent(
    comptime T: type,
    comptime E: type,
    db: *Db,
    arena: Allocator,
    tenant: TenantId,
    context: Context,
    method_name: []const u8,
    idempotency: ?Idempotency,
    codec: anytype,
    comptime create: anytype,
    create_args: anytype,
) Fault!Result(T, E) {
    const idem = idempotency orelse return @call(.auto, create, create_args);
    if (!printable(idem.key) or idem.fingerprint.len != 32) return .{ .err = .invalid_input };
    const lookup_args = [_]Data{
        try tenantValue(arena, tenant),
        Db.text(method_name),
        Db.text(idem.key),
        int64(context.now_ms -% replay_window_ms),
    };
    const stored = try collect(StoredReceipt, arena, db, "SELECT request_fingerprint, result_json FROM command_results " ++
        "WHERE tenant_id = ? AND message_type = ? AND idempotency_key = ? " ++
        "AND outcome = 'accepted' AND committed_at > " ++ sql_time, &lookup_args, stored_receipt_reader);
    switch (stored.len) {
        0 => {},
        1 => {
            if (!std.mem.eql(u8, stored[0].fingerprint, idem.fingerprint)) return .{ .err = .idempotency_key_reused };
            const json = yojson.fromString(arena, stored[0].result) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SyntaxError => return storageFail(db, "Yojson.Json_error"),
            };
            return .{ .ok = try codec.decode(db, arena, json) };
        },
        else => return .{ .err = .unavailable },
    }
    const result = switch (try @call(.auto, create, create_args)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    try purgeExpired(db, arena, tenant, context);
    const encoded = try jsonString(db, arena, try codec.encode(db, arena, result));
    const insert_args = [_]Data{
        try tenantValue(arena, tenant),
        int64(context.correlation_id.toInt64()),
        Db.text(method_name),
        Db.text(encoded),
        int64(context.now_ms),
        Db.text(idem.key),
        blob(idem.fingerprint),
    };
    try db.run("INSERT INTO command_results (tenant_id, message_id, " ++
        "correlation_id, message_type, outcome, result_json, " ++
        "committed_at, idempotency_key, request_fingerprint) VALUES (?, " ++
        "lower(hex(randomblob(16))), ?, ?, 'accepted', ?, " ++ sql_time ++ ", ?, ?)", &insert_args);
    return .{ .ok = result };
}

fn invalidReceipt(db: *Db) error{Db} {
    return storageFail(db, "invalid management receipt");
}

fn encodeValue(db: *Db, arena: Allocator, value: Data) Fault!yojson.Value {
    return switch (value) {
        .null => .null,
        .int => |n| .{ .intlit = try decimal(arena, n) },
        .float => |f| .{ .float = f },
        .text => |s| .{ .string = s },
        .none, .blob => invalidReceipt(db),
    };
}

fn decodeValue(db: *Db, value: yojson.Value) error{Db}!Data {
    return switch (value) {
        .null => .null,
        .int => |n| Db.int(n),
        .intlit => |s| Db.int(int64OfString(s) orelse return storageFail(db, "Failure(\"Int64.of_string\")")),
        .float => |f| real(f),
        .string => |s| Db.text(s),
        else => invalidReceipt(db),
    };
}

fn encodeCreated(comptime Key: type, db: *Db, arena: Allocator, created: Created(Key.Id)) Fault!yojson.Value {
    const id = try Key.stringify(arena, created.id);
    const rev = try revisionText(arena, created.revision);
    const snapshot = created.snapshot orelse {
        const items = try arena.dupe(yojson.Value, &.{ .{ .string = id }, .{ .string = rev } });
        return .{ .list = items };
    };
    const values = try arena.alloc(yojson.Value, snapshot.values.len);
    for (values, snapshot.values) |*out, v| out.* = try encodeValue(db, arena, v);
    const items = try arena.dupe(yojson.Value, &.{ .{ .string = id }, .{ .string = rev }, .{ .list = values } });
    return .{ .list = items };
}

fn decodeCreated(comptime Key: type, db: *Db, arena: Allocator, table: []const u8, json: yojson.Value) Fault!Created(Key.Id) {
    const items = switch (json) {
        .list => |l| l,
        else => return invalidReceipt(db),
    };
    if (items.len != 2 and items.len != 3) return invalidReceipt(db);
    const id_text = switch (items[0]) {
        .string => |s| s,
        else => return invalidReceipt(db),
    };
    const rev_text = switch (items[1]) {
        .string => |s| s,
        else => return invalidReceipt(db),
    };
    var snapshot: ?CreationSnapshot = null;
    if (items.len == 3) {
        const raw = switch (items[2]) {
            .list => |l| l,
            else => return invalidReceipt(db),
        };
        const values = try arena.alloc(Data, raw.len);
        for (values, raw) |*out, v| out.* = try decodeValue(db, v);
        snapshot = .{ .table = table, .values = values };
    }
    return .{
        .id = Key.parse(id_text) orelse return storageFail(db, "invalid persisted management value"),
        .revision = Revision.ofString(rev_text) catch return storageFail(db, "invalid persisted management value"),
        .snapshot = snapshot,
    };
}

fn encodeCursor(arena: Allocator, scope: []const u8, table: []const u8, id: []const u8) Allocator.Error![]const u8 {
    const plain = try std.mem.join(arena, ":", &.{ "1", scope, table, id });
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try arena.alloc(u8, enc.calcSize(plain.len));
    return enc.encode(out, plain);
}

/// OCaml `cursor_start`: the identifier after which the page starts ("" for
/// the first page). `parse` validates the identifier.
fn cursorStart(arena: Allocator, max_length: usize, scope: []const u8, table: []const u8, comptime parse: fn ([]const u8) bool, cursor: ?[]const u8) Allocator.Error!Result([]const u8, Error) {
    const c = cursor orelse return .{ .ok = "" };
    if (c.len > max_length) return .{ .err = .invalid_input };
    const dec = std.base64.url_safe_no_pad.Decoder;
    const size = dec.calcSizeForSlice(c) catch return .{ .err = .invalid_input };
    const decoded = try arena.alloc(u8, size);
    dec.decode(decoded, c) catch return .{ .err = .invalid_input };
    var parts: [4][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, decoded, ':');
    var n: usize = 0;
    while (it.next()) |p| : (n += 1) {
        if (n == 4) return .{ .err = .invalid_input };
        parts[n] = p;
    }
    if (n != 4 or !std.mem.eql(u8, parts[0], "1") or !std.mem.eql(u8, parts[1], scope) or
        !std.mem.eql(u8, parts[2], table)) return .{ .err = .invalid_input };
    if (!std.mem.eql(u8, c, try encodeCursor(arena, scope, table, parts[3]))) return .{ .err = .invalid_input };
    if (!parse(parts[3])) return .{ .err = .invalid_input };
    return .{ .ok = parts[3] };
}

fn Keyed(comptime K: type, comptime Row: type) type {
    return struct { key: K, row: Row };
}

/// OCaml `page`: at most `limit` items; a further row yields the cursor of
/// the last item taken.
fn page(comptime K: type, comptime Row: type, arena: Allocator, limit: usize, rows: []const Keyed(K, Row), encoder: anytype) Allocator.Error!Page(Row) {
    const n = @min(limit, rows.len);
    const items = try arena.alloc(Row, n);
    for (items, rows[0..n]) |*out, r| out.* = r.row;
    const next_cursor = if (rows.len > limit and n > 0) try encoder.encode(arena, rows[n - 1].key) else null;
    return .{ .items = items, .next_cursor = next_cursor };
}

/// One column assignment of an insert or update.
pub const Field = struct { name: []const u8, value: Data };

fn fieldNames(arena: Allocator, fields: []const Field) Allocator.Error![]const []const u8 {
    const names = try arena.alloc([]const u8, fields.len);
    for (names, fields) |*n, f| n.* = f.name;
    return names;
}

// ---------------------------------------------------------------------------
// Identifier kinds (OCaml `Slug_id`, `Eui_id`, the tenant key).

const SlugKey = struct {
    pub const Id = ResourceId;
    pub fn parse(s: []const u8) ?Id {
        return ResourceId.ofString(s) catch null;
    }
    pub fn valid(s: []const u8) bool {
        return parse(s) != null;
    }
    pub fn stringify(arena: Allocator, id: Id) Allocator.Error![]const u8 {
        return arena.dupe(u8, id.toString());
    }
};

const EuiKey = struct {
    pub const Id = Eui64;
    pub fn parse(s: []const u8) ?Id {
        return Eui64.ofString(s) catch null;
    }
    pub fn valid(s: []const u8) bool {
        return parse(s) != null;
    }
    pub fn stringify(arena: Allocator, id: Id) Allocator.Error![]const u8 {
        return euiText(arena, id);
    }
};

const TenantKey = struct {
    pub const Id = TenantId;
    pub fn parse(s: []const u8) ?Id {
        return TenantId.ofString(s) catch null;
    }
    pub fn valid(s: []const u8) bool {
        return parse(s) != null;
    }
    pub fn stringify(arena: Allocator, id: Id) Allocator.Error![]const u8 {
        return arena.dupe(u8, id.toString());
    }
};

const Spec = struct {
    name: []const u8,
    key_column: []const u8 = "id",
    revision_column: []const u8 = "revision",
    touch: []const u8 = ", updated_at = CURRENT_TIMESTAMP",
    columns: []const u8,
    snapshot_columns: []const u8,
};

/// OCaml `Make (Table)`.
fn Repo(comptime Key: type, comptime Row: type, comptime spec: Spec) type {
    return struct {
        pub const Id = Key.Id;
        pub const C = Created(Id);
        const row_filter = "tenant_id = ? AND " ++ spec.key_column ++ " = ?";
        const is_tenant = std.mem.eql(u8, spec.key_column, "tenant_id");

        fn key(arena: Allocator, tenant: TenantId, id: Id) Allocator.Error![2]Data {
            return .{ try tenantValue(arena, tenant), Db.text(try Key.stringify(arena, id)) };
        }

        const row_reader = struct {
            pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Row {
                return checked(rows.db, Row, try Row.ofRow(arena, rows));
            }
        }{};

        fn getInner(db: *Db, arena: Allocator, tenant: TenantId, id: Id) Fault!Result(Row, Error) {
            const k = try key(arena, tenant, id);
            const items = try collect(Row, arena, db, "SELECT " ++ spec.columns ++ " FROM " ++ spec.name ++ " WHERE " ++ row_filter, &k, row_reader);
            return one(Row, items);
        }

        pub fn get(db: *Db, arena: Allocator, tenant: TenantId, id: Id) Result(Row, Error) {
            return protectResult(db, Row, false, getInner(db, arena, tenant, id));
        }

        const KeyedRow = Keyed([]const u8, Row);

        const keyed_reader = struct {
            pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!KeyedRow {
                const id = try arena.dupe(u8, rows.columnText(rows.dataCount() - 1));
                return .{ .key = id, .row = try checked(rows.db, Row, try Row.ofRow(arena, rows)) };
            }
        }{};

        const CursorEncoder = struct {
            scope: []const u8,
            fn encode(self: @This(), arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
                return encodeCursor(arena, self.scope, spec.name, id);
            }
        };

        fn listInner(db: *Db, arena: Allocator, where: []const u8, parameters: []const Data, limit: i64, start: []const u8, scope: []const u8) Fault!Result(Page(Row), Error) {
            const sql = try std.mem.concat(arena, u8, &.{
                "SELECT " ++ spec.columns ++ ", " ++ spec.key_column ++ " FROM " ++ spec.name ++ " WHERE ",
                where,
                spec.key_column ++ " > ? ORDER BY " ++ spec.key_column ++ " LIMIT ?",
            });
            const args = try std.mem.concat(arena, Data, &.{ parameters, &.{ Db.text(start), Db.int(limit + 1) } });
            const rows = try collect(KeyedRow, arena, db, sql, args, keyed_reader);
            return .{ .ok = try page([]const u8, Row, arena, @intCast(limit), rows, CursorEncoder{ .scope = scope }) };
        }

        pub fn listInScope(db: *Db, arena: Allocator, scope: []const u8, where: []const u8, parameters: []const Data, options: ListOptions) Result(Page(Row), Error) {
            if (options.limit < 1 or options.limit > 100) return .{ .err = .invalid_input };
            const start = switch (cursorStart(arena, 256, scope, spec.name, Key.valid, options.cursor) catch return .{ .err = .unavailable }) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            return protectResult(db, Page(Row), false, listInner(db, arena, where, parameters, options.limit, start, scope));
        }

        pub fn list(db: *Db, arena: Allocator, tenant: TenantId, options: ListOptions) Result(Page(Row), Error) {
            const tenant_value = tenantValue(arena, tenant) catch return .{ .err = .unavailable };
            const parameters = arena.dupe(Data, &.{tenant_value}) catch return .{ .err = .unavailable };
            return listInScope(db, arena, tenant.toString(), "tenant_id = ? AND ", parameters, options);
        }

        /// Read the response snapshot without looking up the current row.
        pub fn createdRow(arena: Allocator, created: C) Result(Row, Error) {
            const snapshot = created.snapshot orelse return .{ .err = .unavailable };
            if (!std.mem.eql(u8, snapshot.table, spec.name)) return .{ .err = .unavailable };
            const decoded = Row.ofValues(arena, snapshot.values) catch return .{ .err = .unavailable };
            return switch (decoded) {
                .ok => |r| .{ .ok = r },
                .err => .{ .err = .unavailable },
            };
        }

        const values_reader = struct {
            pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault![]const Data {
                const values = try arena.alloc(Data, rows.dataCount());
                for (values, 0..) |*v, i| v.* = switch (rows.columnData(i)) {
                    .text => |s| Db.text(try arena.dupe(u8, s)),
                    .blob => |s| blob(try arena.dupe(u8, s)),
                    else => |d| d,
                };
                return values;
            }
        }{};

        pub fn capture(db: *Db, arena: Allocator, tenant: TenantId, receipt: C) Fault!C {
            const k = try key(arena, tenant, receipt.id);
            const found = try collect([]const Data, arena, db, "SELECT " ++ spec.snapshot_columns ++ " FROM " ++ spec.name ++ " WHERE " ++ row_filter, &k, values_reader);
            if (found.len != 1) return invalidReceipt(db);
            _ = try checked(db, Row, try Row.ofValues(arena, found[0]));
            var out = receipt;
            out.snapshot = .{ .table = spec.name, .values = found[0] };
            return out;
        }

        pub fn insert(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, rev: Revision, publish: bool, fields: []const Field) Fault!C {
            var names: std.ArrayList([]const u8) = .empty;
            var values: std.ArrayList(Data) = .empty;
            var placeholders: std.ArrayList([]const u8) = .empty;
            if (is_tenant) {
                try names.append(arena, "tenant_id");
                try values.append(arena, try tenantValue(arena, tenant));
            } else {
                try names.appendSlice(arena, &.{ spec.key_column, "tenant_id" });
                try values.appendSlice(arena, &.{ Db.text(try Key.stringify(arena, id)), try tenantValue(arena, tenant) });
            }
            for (fields) |f| {
                try names.append(arena, f.name);
                try values.append(arena, f.value);
            }
            for (names.items) |_| try placeholders.append(arena, "?");
            if (publish) {
                try names.append(arena, "published_at");
                try placeholders.append(arena, "CURRENT_TIMESTAMP");
            }
            const sql = try std.mem.concat(arena, u8, &.{
                "INSERT INTO " ++ spec.name ++ " (",
                try std.mem.join(arena, ", ", names.items),
                ") VALUES (",
                try std.mem.join(arena, ", ", placeholders.items),
                ")",
            });
            try db.run(sql, values.items);
            try audit(db, arena, tenant, context, "create", spec.name, try Key.stringify(arena, id), rev, try fieldNames(arena, fields));
            return .{ .id = id, .revision = rev, .snapshot = null };
        }

        const CreatedCodec = struct {
            pub fn encode(_: CreatedCodec, db: *Db, arena: Allocator, created: C) Fault!yojson.Value {
                return encodeCreated(Key, db, arena, created);
            }
            pub fn decode(_: CreatedCodec, db: *Db, arena: Allocator, json: yojson.Value) Fault!C {
                return decodeCreated(Key, db, arena, spec.name, json);
            }
        };

        fn insertAndCapture(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, rev: Revision, publish: bool, fields: []const Field) Fault!Result(C, Error) {
            const receipt = try insert(db, arena, tenant, context, id, rev, publish, fields);
            return .{ .ok = try capture(db, arena, tenant, receipt) };
        }

        fn createBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, rev: Revision, publish: bool, fields: []const Field) Fault!Result(C, Error) {
            return idempotent(C, Error, db, arena, tenant, context, spec.name ++ ".create", idempotency, CreatedCodec{}, insertAndCapture, .{ db, arena, tenant, context, id, rev, publish, fields });
        }

        pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, rev: Revision, publish: bool, fields: []const Field) Result(C, Error) {
            if (validateContext(context)) |e| return .{ .err = e };
            return protectResult(db, C, false, inTx(db, Result(C, Error), createBody, .{ db, arena, tenant, context, idempotency, id, rev, publish, fields }));
        }

        const revision_reader = struct {
            pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Revision {
                return revision(rows.db, rows.columnInt(0));
            }
        }{};

        fn expect(db: *Db, arena: Allocator, tenant: TenantId, id: Id, expected: Revision) Fault!?Error {
            const k = try key(arena, tenant, id);
            const found = try collect(Revision, arena, db, "SELECT " ++ spec.revision_column ++ " FROM " ++ spec.name ++ " WHERE " ++ row_filter, &k, revision_reader);
            return switch (one(Revision, found)) {
                .err => |e| e,
                .ok => |current| if (current.eql(expected)) null else .{ .conflict = .{ .current_revision = current } },
            };
        }

        fn updateBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected: Revision, fields: []const Field) Fault!Result(Revision, Error) {
            if (try expect(db, arena, tenant, id, expected)) |e| return .{ .err = e };
            const value = expected.toInt64();
            if (value == std.math.maxInt(i64)) return .{ .err = .invalid_input };
            const next = try revision(db, value + 1);
            var assignments: std.ArrayList([]const u8) = .empty;
            var values: std.ArrayList(Data) = .empty;
            for (fields) |f| {
                try assignments.append(arena, try std.mem.concat(arena, u8, &.{ f.name, " = ?" }));
                try values.append(arena, f.value);
            }
            try assignments.append(arena, spec.revision_column ++ " = ?");
            const k = try key(arena, tenant, id);
            try values.append(arena, revisionValue(next));
            try values.appendSlice(arena, &k);
            try values.append(arena, revisionValue(expected));
            const sql = try std.mem.concat(arena, u8, &.{
                "UPDATE " ++ spec.name ++ " SET ",
                try std.mem.join(arena, ", ", assignments.items),
                spec.touch ++ " WHERE " ++ row_filter ++ " AND " ++ spec.revision_column ++ " = ?",
            });
            try db.run(sql, values.items);
            try audit(db, arena, tenant, context, "update", spec.name, try Key.stringify(arena, id), next, try fieldNames(arena, fields));
            return .{ .ok = next };
        }

        pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, fields: []const Field) Result(Revision, Error) {
            if (validateContext(context)) |e| return .{ .err = e };
            return protectResult(db, Revision, false, inTx(db, Result(Revision, Error), updateBody, .{ db, arena, tenant, context, id, expected_revision, fields }));
        }

        fn deleteBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected: Revision, cleanup: ?[]const u8) Fault!Result(void, Error) {
            if (try expect(db, arena, tenant, id, expected)) |e| return .{ .err = e };
            if (is_tenant) try purgeExpired(db, arena, tenant, context);
            const k = try key(arena, tenant, id);
            if (cleanup) |sql| try db.run(sql, &k);
            const args = [_]Data{ k[0], k[1], revisionValue(expected) };
            try db.run("DELETE FROM " ++ spec.name ++ " WHERE " ++ row_filter ++ " AND " ++ spec.revision_column ++ " = ?", &args);
            try audit(db, arena, tenant, context, "delete", spec.name, try Key.stringify(arena, id), expected, &.{});
            return .{ .ok = {} };
        }

        /// Delete after running `cleanup` (SQL bound to the tenant and key).
        pub fn deleteWithCleanup(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, cleanup: ?[]const u8) Result(void, Error) {
            if (validateContext(context)) |e| return .{ .err = e };
            return protectResult(db, void, true, inTx(db, Result(void, Error), deleteBody, .{ db, arena, tenant, context, id, expected_revision, cleanup }));
        }

        pub fn delete(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision) Result(void, Error) {
            return deleteWithCleanup(db, arena, tenant, context, id, expected_revision, null);
        }
    };
}

// ---------------------------------------------------------------------------
// Repositories.

pub const Tenants = struct {
    pub const Row = rows_mod.Tenants;
    pub const Id = TenantId;
    pub const R = Repo(TenantKey, Row, .{
        .name = "tenants",
        .key_column = "tenant_id",
        .columns = Row.columns,
        .snapshot_columns = Row.columns,
    });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;

    /// List all tenants in identifier order. The caller must authorize this
    /// operation for an operator. Global and tenant-scoped cursors are
    /// distinct.
    pub fn listAll(db: *Db, arena: Allocator, options: ListOptions) Result(Page(Row), Error) {
        return R.listInScope(db, arena, "*", "", &.{}, options);
    }

    pub const Write = struct { name: []const u8, enabled: bool };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
        });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, tenant, first_revision, false, f);
    }

    pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, expected_revision: Revision, value: Write) Result(Revision, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, tenant, expected_revision, f);
    }

    pub fn delete(db: *Db, arena: Allocator, tenant: TenantId, context: Context, expected_revision: Revision) Result(void, Error) {
        return R.delete(db, arena, tenant, context, tenant, expected_revision);
    }

    pub const Dependent = struct { resource: []const u8, id: []const u8 };

    /// The kinds of rows that block deleting a tenant. Rows that exist only
    /// with a listed one are left out, such as a gateway's status.
    pub const dependent_kinds = [_]struct { resource: []const u8, table: []const u8, key: []const u8 }{
        .{ .resource = "user", .table = "users", .key = "id" },
        .{ .resource = "api_key", .table = "api_keys", .key = "id" },
        .{ .resource = "network_policy", .table = "network_policies", .key = "id" },
        .{ .resource = "area", .table = "areas", .key = "id" },
        .{ .resource = "gateway", .table = "gateways", .key = "gateway_eui" },
        .{ .resource = "application", .table = "applications", .key = "id" },
        .{ .resource = "device_group", .table = "device_groups", .key = "id" },
        .{ .resource = "device_profile", .table = "device_profiles", .key = "id" },
        .{ .resource = "device", .table = "devices", .key = "dev_eui" },
        .{ .resource = "device_session", .table = "device_sessions", .key = "dev_eui" },
        .{ .resource = "dev_addr_state", .table = "tenant_dev_addr_state", .key = "tenant_id" },
        .{ .resource = "uplink", .table = "uplink_frames", .key = "id" },
        .{ .resource = "downlink", .table = "downlink_queue", .key = "id" },
        .{ .resource = "application_event_sequence", .table = "application_event_sequences", .key = "tenant_id" },
        .{ .resource = "dead_letter", .table = "actor_dead_letters", .key = "id" },
        .{ .resource = "payload_schema", .table = "payload_schemas", .key = "schema_id" },
    };

    const dependent_id_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault![]const u8 {
            return arena.dupe(u8, rows.columnText(0));
        }
    }{};

    /// What blocks deleting the tenant: one row of each kind. A
    /// "command_result" is a create that can still be replayed; it stops
    /// blocking when its replay window ends.
    pub fn dependents(db: *Db, arena: Allocator, tenant: TenantId, context: Context) Fault![]const Dependent {
        var found: std.ArrayList(Dependent) = .empty;
        const value = try tenantValue(arena, tenant);
        inline for (dependent_kinds) |kind| {
            const ids = try collect([]const u8, arena, db, "SELECT CAST(" ++ kind.key ++ " AS TEXT) FROM " ++ kind.table ++ " WHERE tenant_id = ? LIMIT 1", &.{value}, dependent_id_reader);
            for (ids) |id| try found.append(arena, .{ .resource = kind.resource, .id = id });
        }
        const receipts = try collect([]const u8, arena, db, "SELECT message_id FROM command_results WHERE tenant_id = ? AND " ++
            "(idempotency_key IS NULL OR committed_at > " ++ sql_time ++ ") LIMIT 1", &.{ value, int64(context.now_ms -% replay_window_ms) }, dependent_id_reader);
        for (receipts) |id| try found.append(arena, .{ .resource = "command_result", .id = id });
        return found.items;
    }

    pub const Bootstrap = struct {
        name: []const u8,
        gateway_eui: Eui64,
        gateway_name: []const u8,
        net_id: []const u8,
    };

    pub const Bootstrapped = struct {
        tenant: R.C,
        network_policy_id: ResourceId,
        area_id: ResourceId,
        application_id: ResourceId,
        device_group_id: ResourceId,
        device_profile_id: ResourceId,
        gateway_eui: Eui64,
    };

    const Derived = struct {
        network_policy_id: ResourceId,
        area_id: ResourceId,
        application_id: ResourceId,
        device_group_id: ResourceId,
        device_profile_id: ResourceId,
    };

    /// Receipts: the tenant receipt, the gateway EUI and the derived IDs.
    /// A legacy receipt is the gateway EUI alone; the request's tenant and
    /// derived IDs fill in the rest.
    const BootstrapCodec = struct {
        tenant: TenantId,
        derived: Derived,

        fn idText(arena: Allocator, id: ResourceId) Allocator.Error!yojson.Value {
            return .{ .string = try arena.dupe(u8, id.toString()) };
        }

        pub fn encode(_: BootstrapCodec, db: *Db, arena: Allocator, result: Bootstrapped) Fault!yojson.Value {
            const items = try arena.dupe(yojson.Value, &.{
                try encodeCreated(TenantKey, db, arena, result.tenant),
                .{ .string = try euiText(arena, result.gateway_eui) },
                try idText(arena, result.network_policy_id),
                try idText(arena, result.area_id),
                try idText(arena, result.application_id),
                try idText(arena, result.device_group_id),
                try idText(arena, result.device_profile_id),
            });
            return .{ .list = items };
        }

        fn resourceId(db: *Db, value: yojson.Value) error{Db}!ResourceId {
            return switch (value) {
                .string => |s| ResourceId.ofString(s) catch storageFail(db, "invalid persisted management value"),
                else => invalidReceipt(db),
            };
        }

        fn gateway(db: *Db, value: yojson.Value) error{Db}!Eui64 {
            return switch (value) {
                .string => |s| Eui64.ofString(s) catch storageFail(db, "invalid persisted management value"),
                else => invalidReceipt(db),
            };
        }

        pub fn decode(self: BootstrapCodec, db: *Db, arena: Allocator, json: yojson.Value) Fault!Bootstrapped {
            switch (json) {
                .string => return .{
                    .tenant = .{ .id = self.tenant, .revision = first_revision, .snapshot = null },
                    .gateway_eui = try gateway(db, json),
                    .network_policy_id = self.derived.network_policy_id,
                    .area_id = self.derived.area_id,
                    .application_id = self.derived.application_id,
                    .device_group_id = self.derived.device_group_id,
                    .device_profile_id = self.derived.device_profile_id,
                },
                .list => |items| {
                    if (items.len != 7) return invalidReceipt(db);
                    for (items[1..]) |item| if (item != .string) return invalidReceipt(db);
                    return .{
                        .tenant = try decodeCreated(TenantKey, db, arena, "tenants", items[0]),
                        .gateway_eui = try gateway(db, items[1]),
                        .network_policy_id = try resourceId(db, items[2]),
                        .area_id = try resourceId(db, items[3]),
                        .application_id = try resourceId(db, items[4]),
                        .device_group_id = try resourceId(db, items[5]),
                        .device_profile_id = try resourceId(db, items[6]),
                    };
                },
                else => return invalidReceipt(db),
            }
        }
    };

    fn bootstrapInsert(db: *Db, arena: Allocator, tenant: TenantId, context: Context, value: Bootstrap, d: Derived) Fault!Result(Bootstrapped, Error) {
        const name = Db.text(value.name);
        const receipt = try R.insert(db, arena, tenant, context, tenant, first_revision, false, &.{.{ .name = "name", .value = name }});
        _ = try NetworkPolicies.R.insert(db, arena, tenant, context, d.network_policy_id, first_revision, false, &.{
            .{ .name = "name", .value = name },
            .{ .name = "net_id", .value = Db.text(value.net_id) },
        });
        _ = try Areas.R.insert(db, arena, tenant, context, d.area_id, first_revision, false, &.{
            .{ .name = "name", .value = name },
            .{ .name = "network_policy_id", .value = try resource(arena, d.network_policy_id) },
        });
        _ = try Applications.R.insert(db, arena, tenant, context, d.application_id, first_revision, false, &.{
            .{ .name = "name", .value = name },
        });
        _ = try DeviceGroups.R.insert(db, arena, tenant, context, d.device_group_id, first_revision, false, &.{
            .{ .name = "name", .value = name },
            .{ .name = "network_policy_id", .value = try resource(arena, d.network_policy_id) },
        });
        _ = try DeviceProfiles.R.insert(db, arena, tenant, context, d.device_profile_id, first_revision, true, &.{
            .{ .name = "name", .value = name },
            .{ .name = "group_id", .value = try resource(arena, d.device_group_id) },
            .{ .name = "application_id", .value = try resource(arena, d.application_id) },
        });
        _ = try Gateways.R.insert(db, arena, tenant, context, value.gateway_eui, first_revision, false, &.{
            .{ .name = "name", .value = Db.text(value.gateway_name) },
            .{ .name = "area_id", .value = try resource(arena, d.area_id) },
        });
        return .{ .ok = .{
            .tenant = try R.capture(db, arena, tenant, receipt),
            .network_policy_id = d.network_policy_id,
            .area_id = d.area_id,
            .application_id = d.application_id,
            .device_group_id = d.device_group_id,
            .device_profile_id = d.device_profile_id,
            .gateway_eui = value.gateway_eui,
        } };
    }

    fn bootstrapBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, value: Bootstrap, d: Derived) Fault!Result(Bootstrapped, Error) {
        return idempotent(Bootstrapped, Error, db, arena, tenant, context, "tenants.bootstrap", idempotency, BootstrapCodec{ .tenant = tenant, .derived = d }, bootstrapInsert, .{ db, arena, tenant, context, value, d });
    }

    /// Provision the EU868 defaults, published Class A OTAA profile and
    /// first gateway atomically. Derived IDs use the suffixes in the tenancy
    /// IDL.
    pub fn bootstrap(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, value: Bootstrap) Result(Bootstrapped, Error) {
        if (validateContext(context)) |e| return .{ .err = e };
        const slug = tenant.toString();
        var d: Derived = undefined;
        inline for (.{ .{ "network_policy_id", "-network" }, .{ "area_id", "-area" }, .{ "application_id", "-app" }, .{ "device_group_id", "-group" }, .{ "device_profile_id", "-profile" } }) |pair| {
            var buf: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{s}{s}", .{ slug, pair[1] }) catch return .{ .err = .invalid_input };
            @field(d, pair[0]) = ResourceId.ofString(text) catch return .{ .err = .invalid_input };
        }
        return protectResult(db, Bootstrapped, false, inTx(db, Result(Bootstrapped, Error), bootstrapBody, .{ db, arena, tenant, context, idempotency, value, d }));
    }
};

/// OCaml `Tenant` (the tenant repository with `list_all` and `bootstrap`).
pub const Tenant = Tenants;

pub const Users = struct {
    pub const Row = rows_mod.Users;
    pub const Id = ResourceId;
    pub const R = Repo(SlugKey, Row, .{
        .name = "users",
        .columns = Row.columns,
        .snapshot_columns = "id, tenant_id, email, display_name, '', roles_json, enabled, revision, created_at, updated_at",
    });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;
    pub const delete = R.delete;

    pub const Write = struct {
        email: []const u8,
        display_name: ?[]const u8,
        password_hash: []const u8,
        roles_json: []const u8,
        enabled: bool,
    };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "email", .value = Db.text(value.email) },
            .{ .name = "display_name", .value = Db.optText(value.display_name) },
            .{ .name = "password_hash", .value = Db.text(value.password_hash) },
            .{ .name = "roles_json", .value = Db.text(value.roles_json) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
        });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
    }

    pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Write) Result(Revision, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, id, expected_revision, f);
    }
};

pub const NetworkPolicies = struct {
    pub const Row = rows_mod.NetworkPolicies;
    pub const Id = ResourceId;
    pub const R = Repo(SlugKey, Row, .{ .name = "network_policies", .columns = Row.columns, .snapshot_columns = Row.columns });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;
    pub const delete = R.delete;

    pub const Write = struct {
        name: []const u8,
        net_id: []const u8,
        rx1_delay: i64,
        rx2_delay: i64,
        rx2_frequency_hz: i64,
        rx2_data_rate: i64,
        enabled: bool,
    };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "net_id", .value = Db.text(value.net_id) },
            .{ .name = "rx1_delay", .value = int64(value.rx1_delay) },
            .{ .name = "rx2_delay", .value = int64(value.rx2_delay) },
            .{ .name = "rx2_frequency_hz", .value = int64(value.rx2_frequency_hz) },
            .{ .name = "rx2_data_rate", .value = int64(value.rx2_data_rate) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
        });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
    }

    pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Write) Result(Revision, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, id, expected_revision, f);
    }
};

/// Areas and device groups share their write shape.
const PolicyScopedWrite = struct {
    network_policy_id: ResourceId,
    name: []const u8,
    description: ?[]const u8,
    enabled: bool,

    fn fields(arena: Allocator, value: PolicyScopedWrite) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "network_policy_id", .value = try resource(arena, value.network_policy_id) },
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "description", .value = Db.optText(value.description) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
        });
    }
};

fn PolicyScoped(comptime RowT: type, comptime table: []const u8) type {
    return struct {
        pub const Row = RowT;
        pub const Id = ResourceId;
        pub const R = Repo(SlugKey, Row, .{ .name = table, .columns = Row.columns, .snapshot_columns = Row.columns });

        pub const get = R.get;
        pub const createdRow = R.createdRow;
        pub const list = R.list;
        pub const delete = R.delete;

        pub const Write = PolicyScopedWrite;

        pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
            const f = Write.fields(arena, value) catch return .{ .err = .unavailable };
            return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
        }

        pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Write) Result(Revision, Error) {
            const f = Write.fields(arena, value) catch return .{ .err = .unavailable };
            return R.update(db, arena, tenant, context, id, expected_revision, f);
        }
    };
}

pub const Areas = PolicyScoped(rows_mod.Areas, "areas");
pub const DeviceGroups = PolicyScoped(rows_mod.DeviceGroups, "device_groups");

pub const Gateways = struct {
    pub const Row = rows_mod.Gateways;
    pub const Id = Eui64;
    pub const R = Repo(EuiKey, Row, .{ .name = "gateways", .key_column = "gateway_eui", .columns = Row.columns, .snapshot_columns = Row.columns });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;

    pub const Write = struct {
        area_id: ?ResourceId,
        name: []const u8,
        description: ?[]const u8,
        transport: Row.Transport,
        tx_rf_chain: i64,
        antenna_gain_db: f64,
        latitude: ?f64,
        longitude: ?f64,
        altitude_m: ?f64,
        enabled: bool,
        beacon_enabled: bool,
        class_b_downlink: bool,
    };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "area_id", .value = try optResource(arena, value.area_id) },
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "description", .value = Db.optText(value.description) },
            .{ .name = "transport", .value = Db.text(value.transport.wire()) },
            .{ .name = "tx_rf_chain", .value = int64(value.tx_rf_chain) },
            .{ .name = "antenna_gain_db", .value = real(value.antenna_gain_db) },
            .{ .name = "latitude", .value = optional(f64, value.latitude, real) },
            .{ .name = "longitude", .value = optional(f64, value.longitude, real) },
            .{ .name = "altitude_m", .value = optional(f64, value.altitude_m, real) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
            .{ .name = "beacon_enabled", .value = boolValue(value.beacon_enabled) },
            .{ .name = "class_b_downlink", .value = boolValue(value.class_b_downlink) },
        });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
    }

    pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Write) Result(Revision, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, id, expected_revision, f);
    }

    pub fn delete(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision) Result(void, Error) {
        return R.deleteWithCleanup(db, arena, tenant, context, id, expected_revision, "DELETE FROM gateway_status WHERE tenant_id = ? AND gateway_eui = ?");
    }
};

pub const Applications = struct {
    pub const Row = rows_mod.Applications;
    pub const Id = ResourceId;
    pub const R = Repo(SlugKey, Row, .{ .name = "applications", .columns = Row.columns, .snapshot_columns = Row.columns });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;

    pub const Write = struct { name: []const u8, description: ?[]const u8, enabled: bool };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "description", .value = Db.optText(value.description) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
        });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
    }

    pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Write) Result(Revision, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, id, expected_revision, f);
    }

    pub fn delete(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision) Result(void, Error) {
        return R.deleteWithCleanup(db, arena, tenant, context, id, expected_revision, "DELETE FROM application_events WHERE tenant_id = ? AND application_id = ?");
    }
};

pub const DeviceProfiles = struct {
    pub const Row = rows_mod.DeviceProfiles;
    pub const Id = ResourceId;
    pub const R = Repo(SlugKey, Row, .{
        .name = "device_profiles",
        .revision_column = "profile_revision",
        .touch = "",
        .columns = Row.columns,
        .snapshot_columns = Row.columns,
    });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;
    pub const delete = R.delete;

    pub const Write = struct {
        group_id: ResourceId,
        application_id: ResourceId,
        name: []const u8,
        profile_revision: Revision,
        adr_enabled: bool,
        max_data_rate: ?i64,
        rx1_delay: i64,
        device_class: []const u8,
        ping_slot_periodicity: ?i64,
        class_b_timeout_s: ?i64,
    };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "group_id", .value = try resource(arena, value.group_id) },
            .{ .name = "application_id", .value = try resource(arena, value.application_id) },
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "profile_revision", .value = revisionValue(value.profile_revision) },
            .{ .name = "adr_enabled", .value = boolValue(value.adr_enabled) },
            .{ .name = "max_data_rate", .value = optional(i64, value.max_data_rate, int64) },
            .{ .name = "rx1_delay", .value = int64(value.rx1_delay) },
            .{ .name = "device_class", .value = Db.text(value.device_class) },
            .{ .name = "ping_slot_periodicity", .value = optional(i64, value.ping_slot_periodicity, int64) },
            .{ .name = "class_b_timeout_s", .value = optional(i64, value.class_b_timeout_s, int64) },
        });
    }

    /// Create a published, immutable profile revision.
    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, value.profile_revision, true, f);
    }
};

/// Safe, non-secret projection of the active device session used by the
/// management RPC. Session keys, nonces, ADR state and pending MAC commands
/// are deliberately omitted.
pub const DeviceSession = struct {
    activation_id: ActivationId,
    tenant_id: TenantId,
    dev_eui: Eui64,
    dev_addr: DevAddr,
    fcnt_up: i64,
    n_fcnt_down: i64,
    a_fcnt_down: i64,
    conf_fcnt: i64,
    last_seen_at: ?[]const u8,
    version: Revision,
    device_class: domain.ClassC.ProfileClass,
    class_b_active: ?bool,
    ping_slot_periodicity: ?i64,
    last_class_b_uplink_at: ?i64,
};

pub const DeviceSessions = struct {
    const Reader = struct {
        fn optionalInt(rows: *const Db.Rows, index: usize) Fault!?i64 {
            return switch (rows.columnData(index)) {
                .null => null,
                .int => |value| value,
                else => storageFail(rows.db, "invalid device session projection"),
            };
        }

        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!DeviceSession {
            const db = rows.db;
            const device_class = if (std.mem.eql(u8, rows.columnText(10), "A")) domain.ClassC.ProfileClass.a else if (std.mem.eql(u8, rows.columnText(10), "B")) domain.ClassC.ProfileClass.b else if (std.mem.eql(u8, rows.columnText(10), "C")) domain.ClassC.ProfileClass.c else return storageFail(db, "invalid device class");
            const class_b = if (try optionalInt(rows, 11)) |value| switch (value) {
                0 => false,
                1 => true,
                else => return storageFail(db, "invalid Class B state"),
            } else null;
            const seen = switch (rows.columnData(8)) {
                .null => null,
                .text => |value| try arena.dupe(u8, value),
                else => return storageFail(db, "invalid last_seen_at"),
            };
            return .{
                .activation_id = ActivationId.ofInt64(rows.columnInt(0)) catch return storageFail(db, "invalid persisted management value"),
                .tenant_id = TenantId.ofString(rows.columnText(1)) catch return storageFail(db, "invalid persisted management value"),
                .dev_eui = Eui64.ofString(rows.columnText(2)) catch return storageFail(db, "invalid persisted management value"),
                .dev_addr = DevAddr.ofInt64(rows.columnInt(3)) catch return storageFail(db, "invalid persisted management value"),
                .fcnt_up = rows.columnInt(4),
                .n_fcnt_down = rows.columnInt(5),
                .a_fcnt_down = rows.columnInt(6),
                .conf_fcnt = rows.columnInt(7),
                .last_seen_at = seen,
                .version = Revision.ofInt64(rows.columnInt(9)) catch return storageFail(db, "invalid persisted management value"),
                .class_b_active = class_b,
                .device_class = device_class,
                .ping_slot_periodicity = try optionalInt(rows, 12),
                .last_class_b_uplink_at = try optionalInt(rows, 13),
            };
        }
    }{};

    pub fn get(db: *Db, arena: Allocator, tenant: TenantId, dev_eui: Eui64) Result(DeviceSession, Error) {
        const tenant_arg = tenantValue(arena, tenant) catch return .{ .err = .unavailable };
        const dev_eui_arg = eui(arena, dev_eui) catch return .{ .err = .unavailable };
        const args = [_]Data{ tenant_arg, dev_eui_arg };
        const query =
            "SELECT s.activation_id, s.tenant_id, s.dev_eui, s.dev_addr, s.fcnt_up, " ++
            "s.n_fcnt_down, s.a_fcnt_down, s.conf_fcnt, s.last_seen_at, a.version, " ++
            "p.device_class, " ++
            "CASE WHEN p.device_class = 'B' THEN coalesce(c.class_b_bit, 0) ELSE NULL END, " ++
            "CASE WHEN p.device_class = 'B' THEN coalesce(c.ping_slot_periodicity, p.ping_slot_periodicity) ELSE NULL END, " ++
            "c.last_class_b_uplink_ms FROM device_sessions s " ++
            "JOIN device_activations a USING (tenant_id, activation_id) " ++
            "JOIN devices d ON d.tenant_id = s.tenant_id AND d.dev_eui = s.dev_eui " ++
            "JOIN device_profiles p ON p.tenant_id = d.tenant_id AND p.id = d.device_profile_id " ++
            "LEFT JOIN device_class_b_state c USING (tenant_id, activation_id) " ++
            "WHERE s.tenant_id = ? AND s.dev_eui = ? AND s.active = 1 AND a.ended_at IS NULL";
        const found = collect(DeviceSession, arena, db, query, &args, Reader) catch return .{ .err = .unavailable };
        return switch (found.len) {
            0 => .{ .err = .not_found },
            1 => .{ .ok = found[0] },
            else => .{ .err = .unavailable },
        };
    }
};

pub const Devices = struct {
    pub const Row = rows_mod.Devices;
    pub const Id = Eui64;
    pub const R = Repo(EuiKey, Row, .{
        .name = "devices",
        .key_column = "dev_eui",
        .columns = Row.columns,
        .snapshot_columns = "dev_eui, tenant_id, join_eui, device_profile_id, name, description, 'configured', enabled, revision, created_at, updated_at",
    });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;
    pub const delete = R.delete;

    pub const Write = struct {
        join_eui: Eui64,
        device_profile_id: ResourceId,
        name: []const u8,
        description: ?[]const u8,
        join_credential_ref: []const u8,
        enabled: bool,
    };

    pub const Update = struct {
        device_profile_id: ResourceId,
        name: []const u8,
        description: ?[]const u8,
        enabled: bool,
    };

    fn updateFields(arena: Allocator, join_eui: ?Eui64, value: Update) Allocator.Error![]const Field {
        var out: std.ArrayList(Field) = .empty;
        if (join_eui) |j| try out.append(arena, .{ .name = "join_eui", .value = try eui(arena, j) });
        try out.appendSlice(arena, &.{
            .{ .name = "device_profile_id", .value = try resource(arena, value.device_profile_id) },
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "description", .value = Db.optText(value.description) },
            .{ .name = "enabled", .value = boolValue(value.enabled) },
        });
        return out.items;
    }

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        const rest = try updateFields(arena, null, .{
            .device_profile_id = value.device_profile_id,
            .name = value.name,
            .description = value.description,
            .enabled = value.enabled,
        });
        const head = [_]Field{
            .{ .name = "join_eui", .value = try eui(arena, value.join_eui) },
            .{ .name = "join_credential_ref", .value = Db.text(value.join_credential_ref) },
        };
        return std.mem.concat(arena, Field, &.{ &head, rest });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
    }

    /// Update device metadata and its profile assignment. `join_eui`
    /// changes the lookup for future joins; the caller coordinates it with
    /// the join service. The credential reference and active session are
    /// preserved.
    pub fn update(db: *Db, arena: Allocator, join_eui: ?Eui64, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Update) Result(Revision, Error) {
        const f = updateFields(arena, join_eui, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, id, expected_revision, f);
    }
};

pub const ApiKeys = struct {
    pub const Row = rows_mod.ApiKeys.Metadata;
    pub const Id = ResourceId;
    pub const R = Repo(SlugKey, Row, .{
        .name = "api_keys",
        .touch = "",
        .columns = rows_mod.ApiKeys.metadata_columns,
        .snapshot_columns = rows_mod.ApiKeys.metadata_columns,
    });

    pub const get = R.get;
    pub const createdRow = R.createdRow;
    pub const list = R.list;
    pub const delete = R.delete;

    pub const Write = struct {
        user_id: ?ResourceId,
        name: []const u8,
        key_prefix: []const u8,
        secret_hash: []const u8,
        scopes_json: []const u8,
        expires_at: ?[]const u8,
    };

    pub const Update = struct {
        user_id: ?ResourceId,
        name: []const u8,
        scopes_json: []const u8,
        expires_at: ?[]const u8,
    };

    fn fields(arena: Allocator, value: Write) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "user_id", .value = try optResource(arena, value.user_id) },
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "key_prefix", .value = Db.text(value.key_prefix) },
            .{ .name = "secret_hash", .value = blob(value.secret_hash) },
            .{ .name = "scopes_json", .value = Db.text(value.scopes_json) },
            .{ .name = "expires_at", .value = Db.optText(value.expires_at) },
        });
    }

    fn updateFields(arena: Allocator, value: Update) Allocator.Error![]const Field {
        return arena.dupe(Field, &.{
            .{ .name = "user_id", .value = try optResource(arena, value.user_id) },
            .{ .name = "name", .value = Db.text(value.name) },
            .{ .name = "scopes_json", .value = Db.text(value.scopes_json) },
            .{ .name = "expires_at", .value = Db.optText(value.expires_at) },
        });
    }

    pub fn create(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, id: Id, value: Write) Result(R.C, Error) {
        const f = fields(arena, value) catch return .{ .err = .unavailable };
        return R.create(db, arena, tenant, context, idempotency, id, first_revision, false, f);
    }

    pub fn update(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision, value: Update) Result(Revision, Error) {
        const f = updateFields(arena, value) catch return .{ .err = .unavailable };
        return R.update(db, arena, tenant, context, id, expected_revision, f);
    }

    fn revokeBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected: Revision) Fault!Result(Revision, Error) {
        const key = switch (try R.getInner(db, arena, tenant, id)) {
            .ok => |k| k,
            .err => |e| return .{ .err = e },
        };
        if (key.revoked_at != null) return .{ .ok = key.revision };
        if (!key.revision.eql(expected)) return .{ .err = .{ .conflict = .{ .current_revision = key.revision } } };
        if (key.revision.toInt64() == std.math.maxInt(i64)) return .{ .err = .invalid_input };
        const next = try revision(db, key.revision.toInt64() + 1);
        const k = try R.key(arena, tenant, id);
        const args = [_]Data{ int64(context.now_ms), revisionValue(next), k[0], k[1], revisionValue(expected) };
        try db.run("UPDATE api_keys SET revoked_at = " ++ sql_time ++ ", revision = ? WHERE " ++ R.row_filter ++ " AND revision = ?", &args);
        try audit(db, arena, tenant, context, "revoke", "api_keys", try SlugKey.stringify(arena, id), next, &.{"revoked_at"});
        return .{ .ok = next };
    }

    /// Revoke an active key and increment its revision. Repeated
    /// revocation returns the existing revision.
    pub fn revokeKey(db: *Db, arena: Allocator, tenant: TenantId, context: Context, id: Id, expected_revision: Revision) Result(Revision, Error) {
        if (validateContext(context)) |e| return .{ .err = e };
        return protectResult(db, Revision, false, inTx(db, Result(Revision, Error), revokeBody, .{ db, arena, tenant, context, id, expected_revision }));
    }

    const key_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!rows_mod.ApiKeys {
            return checked(rows.db, rows_mod.ApiKeys, try rows_mod.ApiKeys.ofRow(arena, rows));
        }
    }{};

    fn lookupInner(db: *Db, arena: Allocator, tenant: TenantId, id: Id) Fault!Result(rows_mod.ApiKeys, Error) {
        const args = [_]Data{ try tenantValue(arena, tenant), try resource(arena, id) };
        const found = try collect(rows_mod.ApiKeys, arena, db, "SELECT " ++ rows_mod.ApiKeys.columns ++ " FROM api_keys WHERE tenant_id = ? AND id = ?", &args, key_reader);
        return one(rows_mod.ApiKeys, found);
    }

    /// Load the stored verifier hash for an already resolved tenant.
    pub fn lookupKey(db: *Db, arena: Allocator, tenant: TenantId, id: Id) Result(rows_mod.ApiKeys, Error) {
        return protectResult(db, rows_mod.ApiKeys, false, lookupInner(db, arena, tenant, id));
    }
};

pub const Downlinks = struct {
    pub const Priority = enum {
        normal,
        high,

        pub fn wire(self: Priority) []const u8 {
            return @tagName(self);
        }
    };

    pub const Request = struct {
        correlation_id: []const u8,
        dev_eui: Eui64,
        fport: i64,
        payload: []const u8,
        priority: Priority,
        expires_at_ms: ?i64,
        /// The schema that `payload` was encoded with.
        schema: ?PayloadSchemaRef = null,
    };

    pub const Enqueued = struct {
        id: i64,
        activation_id: ActivationId,
        created_at_ms: i64,
    };

    const Codec = struct {
        pub fn encode(_: Codec, _: *Db, arena: Allocator, e: Enqueued) Fault!yojson.Value {
            var buf: [19]u8 = undefined;
            const items = try arena.dupe(yojson.Value, &.{
                .{ .string = try decimal(arena, e.id) },
                .{ .string = try arena.dupe(u8, e.activation_id.toString(&buf)) },
                .{ .string = try decimal(arena, e.created_at_ms) },
            });
            return .{ .list = items };
        }

        fn int64Of(db: *Db, value: yojson.Value) error{Db}!i64 {
            return switch (value) {
                .string => |s| int64OfString(s) orelse storageFail(db, "Failure(\"Int64.of_string\")"),
                else => invalidReceipt(db),
            };
        }

        pub fn decode(_: Codec, db: *Db, _: Allocator, json: yojson.Value) Fault!Enqueued {
            const items = switch (json) {
                .list => |l| l,
                else => return invalidReceipt(db),
            };
            if (items.len != 3) return invalidReceipt(db);
            for (items) |item| if (item != .string) return invalidReceipt(db);
            return .{
                .id = try int64Of(db, items[0]),
                .activation_id = ActivationId.ofString(items[1].string) catch return storageFail(db, "invalid persisted management value"),
                .created_at_ms = try int64Of(db, items[2]),
            };
        }
    };

    const enqueued_reader = struct {
        pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Enqueued {
            return .{
                .id = rows.columnInt(0),
                .activation_id = ActivationId.ofInt64(rows.columnInt(1)) catch return storageFail(rows.db, "invalid persisted management value"),
                .created_at_ms = rows.columnInt(2),
            };
        }
    }{};

    fn insertQueued(db: *Db, arena: Allocator, tenant: TenantId, context: Context, request: Request) Fault!Result(Enqueued, Error) {
        if (request.expires_at_ms) |expiry| {
            if (expiry <= context.now_ms or expiry -% context.now_ms > 604_800_000) return .{ .err = .invalid_input };
        }
        const args = [_]Data{
            Db.text(request.correlation_id),
            Db.int(request.fport),
            blob(request.payload),
            Db.text(request.priority.wire()),
            optional(i64, request.expires_at_ms, int64),
            int64(context.now_ms),
            if (request.schema) |s| Db.text(s.schema_id) else .null,
            if (request.schema) |s| Db.int(s.version) else .null,
            try tenantValue(arena, tenant),
            try eui(arena, request.dev_eui),
        };
        const found = try collect(Enqueued, arena, db,
            \\
            \\INSERT INTO downlink_queue
            \\  (tenant_id, dev_eui, activation_id, correlation_id, fport, payload,
            \\   priority, status, expires_at_ms, created_at_ms, schema_id, schema_version)
            \\SELECT s.tenant_id, s.dev_eui, s.activation_id, ?, ?, ?, ?, 'queued', ?, ?, ?, ?
            \\FROM device_sessions AS s JOIN device_activations AS a USING (tenant_id, activation_id)
            \\WHERE s.tenant_id = ? AND s.dev_eui = ? AND s.active = 1 AND a.ended_at IS NULL
            \\RETURNING id, activation_id, created_at_ms
            \\
        , &args, enqueued_reader);
        const inserted = one(Enqueued, found);
        switch (inserted) {
            .err => return inserted,
            .ok => |receipt| {
                try db.run("INSERT INTO audit_events (id, tenant_id, actor_type, actor_id, action, resource_type, resource_id, correlation_id, result, detail_json, created_at) VALUES (lower(hex(randomblob(16))), ?, 'api_key', ?, 'enqueue', 'downlink', ?, ?, 'success', '{\"fields\":[\"dev_eui\",\"correlation_id\",\"fport\",\"payload\",\"priority\",\"expires_at\"]}', strftime('%Y-%m-%d %H:%M:%f', ? / 1000.0, 'unixepoch'))", &.{ try tenantValue(arena, tenant), Db.text(context.key_id.toString()), Db.text(try decimal(arena, receipt.id)), Db.text(try decimal(arena, context.correlation_id.toInt64())), int64(context.now_ms) });
                return inserted;
            },
        }
    }

    fn enqueueBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, request: Request) Fault!Result(Enqueued, Error) {
        return idempotent(Enqueued, Error, db, arena, tenant, context, "downlinks.enqueue", idempotency, Codec{}, insertQueued, .{ db, arena, tenant, context, request });
    }

    /// Enqueue against the current active session. `not_found` means no
    /// active session for that tenant and device. A reused correlation ID
    /// returns `already_exists`. An idempotent replay returns the original
    /// enqueue receipt. EU868 data-rate validation belongs to the caller.
    pub fn enqueue(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, request: Request) Result(Enqueued, Error) {
        if (validateContext(context)) |e| return .{ .err = e };
        if (!printable(request.correlation_id) or request.fport < 1 or request.fport > 223 or
            request.payload.len < 1 or request.payload.len > 222) return .{ .err = .invalid_input };
        return protectResult(db, Enqueued, false, inTx(db, Result(Enqueued, Error), enqueueBody, .{ db, arena, tenant, context, idempotency, request }));
    }
};

/// OCaml `Int64.of_string`; null where OCaml raises `Failure`.
const intOfString = @import("compat").parse.intOfString;
const int64OfString = @import("compat").parse.int64OfString;

pub const PayloadSchema = struct {
    pub const Conflict = enum { immutable_version };

    pub const SchemaError = union(enum) {
        not_found,
        conflict: Conflict,
        idempotency_key_reused,
        quota_exceeded,
        invalid_input,
        unavailable,
    };

    pub const Entry = struct {
        reference: PayloadSchemaRef,
        schema: wiretype.Schema,
        created_at: []const u8,
        created_by_key_id: ResourceId,
    };

    pub const format = "wiretype/1";
    const table = "payload_schemas";

    const entry_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Entry {
            const db = rows.db;
            const schema_id = rows.columnText(0);
            const version = rows.columnInt(1);
            const stored_format = rows.columnText(2);
            const content_hash = rows.columnText(3);
            const descriptor = try arena.dupe(u8, rows.columnText(4));
            const schema = switch (try wiretype.Schema.ofString(arena, descriptor)) {
                .ok => |s| s,
                .err => return storageFail(db, "invalid persisted management value"),
            };
            const stored = try arena.create(wiretype.Schema);
            stored.* = schema;
            const reference = PayloadSchemaRef.ofSchema(stored);
            if (!(std.mem.eql(u8, schema_id, reference.schema_id) and version == reference.version and
                std.mem.eql(u8, stored_format, format) and std.mem.eql(u8, content_hash, &reference.content_hash) and
                std.mem.eql(u8, descriptor, wiretype.Canonical.toString(stored))))
                return storageFail(db, "invalid persisted payload schema");
            const created_at = try arena.dupe(u8, rows.columnText(5));
            const created_by_key_id = ResourceId.ofString(rows.columnText(6)) catch return storageFail(db, "invalid persisted management value");
            return .{ .reference = reference, .schema = stored.*, .created_at = created_at, .created_by_key_id = created_by_key_id };
        }
    }{};

    const select = "SELECT schema_id, version, format, content_hash, descriptor, created_at, " ++
        "created_by_key_id FROM payload_schemas WHERE tenant_id = ?";

    fn lookup(db: *Db, arena: Allocator, tenant: TenantId, schema_id: []const u8, version: i64) Fault!?Entry {
        const args = [_]Data{ try tenantValue(arena, tenant), Db.text(schema_id), Db.int(version) };
        const found = try collect(Entry, arena, db, select ++ " AND schema_id = ? AND version = ?", &args, entry_reader);
        return switch (found.len) {
            0 => null,
            1 => found[0],
            else => storageFail(db, "duplicate payload schema version"),
        };
    }

    /// Every fault is `unavailable` (the OCaml module-local `protect_result`).
    fn protectSchema(comptime T: type, result: Fault!Result(T, SchemaError)) Result(T, SchemaError) {
        return result catch .{ .err = .unavailable };
    }

    fn findInner(db: *Db, arena: Allocator, tenant: TenantId, schema_id: []const u8, version: i64) Fault!Result(Entry, SchemaError) {
        const entry = (try lookup(db, arena, tenant, schema_id, version)) orelse return .{ .err = .not_found };
        return .{ .ok = entry };
    }

    /// Load and revalidate the stored descriptor and its identity.
    pub fn find(db: *Db, arena: Allocator, tenant: TenantId, schema_id: []const u8, version: i64) Result(Entry, SchemaError) {
        return protectSchema(Entry, findInner(db, arena, tenant, schema_id, version));
    }

    pub const UplinkRef = struct { uplink_id: i64, reference: PayloadSchemaRef };

    const ref_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!UplinkRef {
            return .{ .uplink_id = rows.columnInt(0), .reference = try payload_refs.ofRow(arena, rows, 1) };
        }
    }{};

    fn refsInner(db: *Db, arena: Allocator, tenant: TenantId, uplink_ids: []const i64) Fault!Result([]const UplinkRef, SchemaError) {
        const placeholders = try arena.alloc([]const u8, uplink_ids.len);
        @memset(placeholders, "?");
        const sql = try std.mem.concat(arena, u8, &.{
            "SELECT r.uplink_id, r.schema_id, r.schema_version, " ++
                "s.content_hash FROM uplink_payload_refs r JOIN " ++
                "payload_schemas s ON s.tenant_id = r.tenant_id AND " ++
                "s.schema_id = r.schema_id AND s.version = " ++
                "r.schema_version WHERE r.tenant_id = ? AND r.uplink_id IN " ++
                "(",
            try std.mem.join(arena, ", ", placeholders),
            ") ORDER BY r.uplink_id",
        });
        const args = try arena.alloc(Data, uplink_ids.len + 1);
        args[0] = try tenantValue(arena, tenant);
        for (args[1..], uplink_ids) |*a, id| a.* = int64(id);
        return .{ .ok = try collect(UplinkRef, arena, db, sql, args, ref_reader) };
    }

    /// Load committed refs in ascending uplink ID order. Missing and unbound
    /// uplinks are omitted. Repeated IDs yield one result. A batch of more
    /// than 100 IDs returns `invalid_input`.
    pub fn refsForUplinks(db: *Db, arena: Allocator, tenant: TenantId, uplink_ids: []const i64) Result([]const UplinkRef, SchemaError) {
        if (uplink_ids.len > 100) return .{ .err = .invalid_input };
        if (uplink_ids.len == 0) return .{ .ok = &.{} };
        return protectSchema([]const UplinkRef, refsInner(db, arena, tenant, uplink_ids));
    }

    const count_reader = struct {
        pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!i64 {
            return rows.columnInt(0);
        }
    }{};

    const text_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault![]const u8 {
            return arena.dupe(u8, rows.columnText(0));
        }
    }{};

    fn registration(arena: Allocator, schema_id: []const u8, version: i64) Allocator.Error!yojson.Value {
        return .{ .list = try arena.dupe(yojson.Value, &.{ .{ .string = schema_id }, .{ .string = try decimal(arena, version) } }) };
    }

    /// Receipts: the schema ID and version. The row itself never changes.
    const RegisterCodec = struct {
        tenant: TenantId,

        pub fn encode(_: RegisterCodec, _: *Db, arena: Allocator, entry: Entry) Fault!yojson.Value {
            return registration(arena, entry.reference.schema_id, entry.reference.version);
        }

        pub fn decode(self: RegisterCodec, db: *Db, arena: Allocator, json: yojson.Value) Fault!Entry {
            if (json != .list or json.list.len != 2 or json.list[0] != .string or json.list[1] != .string) return invalidReceipt(db);
            const version = int64OfString(json.list[1].string) orelse return invalidReceipt(db);
            return (try lookup(db, arena, self.tenant, json.list[0].string, version)) orelse invalidReceipt(db);
        }
    };

    fn registerBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, max_versions: i64, schema: *const wiretype.Schema) Fault!Result(Entry, SchemaError) {
        return idempotent(Entry, SchemaError, db, arena, tenant, context, table ++ ".register", idempotency, RegisterCodec{ .tenant = tenant }, insertVersion, .{ db, arena, tenant, context, max_versions, schema });
    }

    fn insertVersion(db: *Db, arena: Allocator, tenant: TenantId, context: Context, max_versions: i64, schema: *const wiretype.Schema) Fault!Result(Entry, SchemaError) {
        const reference = PayloadSchemaRef.ofSchema(schema);
        if (try lookup(db, arena, tenant, reference.schema_id, reference.version)) |entry| {
            if (std.mem.eql(u8, &entry.reference.content_hash, &reference.content_hash)) return .{ .ok = entry };
            return .{ .err = .{ .conflict = .immutable_version } };
        }
        const tenant_parameter = try tenantValue(arena, tenant);
        const count = try collect(i64, arena, db, "SELECT count(*) FROM payload_schemas WHERE tenant_id = ?", &.{tenant_parameter}, count_reader);
        if (count.len != 1) return storageFail(db, "missing payload schema count");
        if (count[0] >= max_versions) return .{ .err = .quota_exceeded };
        const created_by_key_id = context.key_id;
        const args = [_]Data{
            tenant_parameter,
            Db.text(reference.schema_id),
            Db.int(reference.version),
            Db.text(format),
            Db.text(&reference.content_hash),
            Db.text(wiretype.Canonical.toString(schema)),
            try resource(arena, created_by_key_id),
            int64(context.now_ms),
        };
        const created = try collect([]const u8, arena, db, "INSERT INTO payload_schemas (tenant_id, " ++
            "schema_id, version, format, content_hash, " ++
            "descriptor, created_by_key_id, created_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, " ++ sql_time ++ ") RETURNING created_at", &args, text_reader);
        if (created.len != 1) return storageFail(db, "missing payload schema timestamp");
        try audit(db, arena, tenant, context, "register", table, reference.schema_id, try revision(db, reference.version), &.{ "content_hash", "format" });
        return .{ .ok = .{ .reference = reference, .schema = schema.*, .created_at = created[0], .created_by_key_id = created_by_key_id } };
    }

    /// Register and audit a new immutable version in one writer
    /// transaction. A matching content hash returns the existing entry, and so
    /// does a replay with the same idempotency key. A
    /// different hash for the same ID and version returns
    /// `conflict.immutable_version`. `max_versions` (default 1000) bounds the
    /// tenant's versions; a nonpositive bound is `error.InvalidArgument`.
    pub fn register(db: *Db, arena: Allocator, tenant: TenantId, context: Context, idempotency: ?Idempotency, max_versions: ?i64, schema: *const wiretype.Schema) error{InvalidArgument}!Result(Entry, SchemaError) {
        const bound = max_versions orelse 1000;
        if (bound <= 0) return error.InvalidArgument;
        if (validateContext(context) != null) return .{ .err = .invalid_input };
        return protectSchema(Entry, inTx(db, Result(Entry, SchemaError), registerBody, .{ db, arena, tenant, context, idempotency, bound, schema }));
    }

    fn deleteBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, schema_id: []const u8, version: i64) Fault!Result(void, Error) {
        if ((try lookup(db, arena, tenant, schema_id, version)) == null) return .{ .err = .not_found };
        const scope = try tenantValue(arena, tenant);
        try db.run("DELETE FROM payload_schemas WHERE tenant_id = ? AND schema_id = ? AND version = ?", &.{ scope, Db.text(schema_id), Db.int(version) });
        // A receipt of its registration would promise a version that is gone.
        const receipt = try jsonString(db, arena, try registration(arena, schema_id, version));
        try db.run("DELETE FROM command_results WHERE tenant_id = ? AND message_type = '" ++ table ++ ".register' AND result_json = ?", &.{ scope, Db.text(receipt) });
        try audit(db, arena, tenant, context, "delete", table, schema_id, try revision(db, version), &.{});
        return .{ .ok = {} };
    }

    /// Delete and audit a version. `resource_in_use` if a binding, or a
    /// stored uplink or downlink, still refers to it: see `users`.
    pub fn delete(db: *Db, arena: Allocator, tenant: TenantId, context: Context, schema_id: []const u8, version: i64) Result(void, Error) {
        if (validateContext(context)) |e| return .{ .err = e };
        return protectResult(db, void, true, inTx(db, Result(void, Error), deleteBody, .{ db, arena, tenant, context, schema_id, version }));
    }

    /// What keeps a version from being deleted: its bindings (at most 18),
    /// one uplink and one downlink.
    pub fn users(db: *Db, arena: Allocator, tenant: TenantId, schema_id: []const u8, version: i64) Fault![]const Tenants.Dependent {
        var found: std.ArrayList(Tenants.Dependent) = .empty;
        const args = [_]Data{ try tenantValue(arena, tenant), Db.text(schema_id), Db.int(version) };
        const filter = " WHERE tenant_id = ? AND schema_id = ? AND schema_version = ? ";
        inline for (.{
            .{ "payload_binding", "SELECT device_profile_id || '/' || direction || '/' || fport FROM payload_bindings" ++ filter ++ "LIMIT 18" },
            .{ "uplink", "SELECT CAST(uplink_id AS TEXT) FROM uplink_payload_refs" ++ filter ++ "LIMIT 1" },
            .{ "downlink", "SELECT CAST(id AS TEXT) FROM downlink_queue" ++ filter ++ "LIMIT 1" },
        }) |kind| {
            for (try collect([]const u8, arena, db, kind[1], &args, text_reader)) |id| try found.append(arena, .{ .resource = kind[0], .id = id });
        }
        return found.items;
    }

    pub const Key = struct { schema_id: []const u8, version: i64 };

    fn cursorKey(arena: Allocator, key: Key) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{d}", .{ key.schema_id, key.version });
    }

    fn parseKey(value: []const u8) ?Key {
        const slash = std.mem.indexOfScalar(u8, value, '/') orelse return null;
        const schema_id = value[0..slash];
        const encoded_version = value[slash + 1 ..];
        if (std.mem.indexOfScalar(u8, encoded_version, '/') != null) return null;
        const version = intOfString(encoded_version) orelse return null;
        if (version <= 0 or version > 2147483647) return null;
        var buf: [20]u8 = undefined;
        if (!std.mem.eql(u8, encoded_version, std.fmt.bufPrint(&buf, "{d}", .{version}) catch return null)) return null;
        if (schema_id.len == 0 or schema_id.len > 128) return null;
        for (schema_id) |c| switch (c) {
            'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => return null,
        };
        return .{ .schema_id = schema_id, .version = version };
    }

    fn validKey(value: []const u8) bool {
        return parseKey(value) != null;
    }

    const KeyedEntry = Keyed(Key, Entry);

    const keyed_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!KeyedEntry {
            const entry = try entry_reader.read(arena, rows);
            return .{ .key = .{ .schema_id = entry.reference.schema_id, .version = entry.reference.version }, .row = entry };
        }
    }{};

    const Encoder = struct {
        scope: []const u8,
        fn encode(self: @This(), arena: Allocator, key: Key) Allocator.Error![]const u8 {
            return encodeCursor(arena, self.scope, table, try cursorKey(arena, key));
        }
    };

    fn listInner(db: *Db, arena: Allocator, tenant: TenantId, limit: i64, start: []const u8) Fault!Result(Page(Entry), SchemaError) {
        var where: []const u8 = "";
        var args: std.ArrayList(Data) = .empty;
        try args.append(arena, try tenantValue(arena, tenant));
        if (start.len != 0) {
            const key = parseKey(start) orelse return .{ .err = .invalid_input };
            where = " AND (schema_id, version) > (?, ?)";
            try args.appendSlice(arena, &.{ Db.text(key.schema_id), Db.int(key.version) });
        }
        try args.append(arena, Db.int(limit + 1));
        const sql = try std.mem.concat(arena, u8, &.{ select, where, " ORDER BY schema_id, version LIMIT ?" });
        const rows = try collect(KeyedEntry, arena, db, sql, args.items, keyed_reader);
        return .{ .ok = try page(Key, Entry, arena, fitting(rows[0..@min(rows.len, @as(usize, @intCast(limit)))]), rows, Encoder{ .scope = tenant.toString() }) };
    }

    /// How many of `rows` fit in a page; the first always does.
    fn fitting(rows: []const KeyedEntry) usize {
        var bytes: usize = 0;
        for (rows, 0..) |row, i| {
            bytes += wiretype.Canonical.toString(&row.row.schema).len;
            if (i > 0 and bytes > max_page_bytes) return i;
        }
        return @max(rows.len, 1);
    }

    /// The descriptors of one page take at most this much, so that the page
    /// fits the 1 MiB frame of an RPC reply.
    const max_page_bytes = 512 * 1024;

    /// List in `(schema_id, version)` order using tenant-bound cursors. Large
    /// descriptors make a page shorter than `options.limit`.
    pub fn list(db: *Db, arena: Allocator, tenant: TenantId, options: ListOptions) Result(Page(Entry), SchemaError) {
        if (options.limit < 1 or options.limit > 100) return .{ .err = .invalid_input };
        const start = switch (cursorStart(arena, 320, tenant.toString(), table, validKey, options.cursor) catch return .{ .err = .unavailable }) {
            .ok => |s| s,
            .err => return .{ .err = .invalid_input },
        };
        return protectSchema(Page(Entry), listInner(db, arena, tenant, options.limit, start));
    }
};

pub const PayloadBinding = struct {
    pub const Entry = struct {
        key: PayloadBindingKey,
        reference: PayloadSchemaRef,
        revision: Revision,
        created_at: []const u8,
        updated_at: []const u8,
    };

    const table = "payload_bindings";

    fn direction(db: *Db, value: []const u8) error{Db}!PayloadBindingKey.Direction {
        if (std.mem.eql(u8, value, "uplink")) return .uplink;
        if (std.mem.eql(u8, value, "downlink")) return .downlink;
        return storageFail(db, "invalid persisted payload binding direction");
    }

    fn parameters(arena: Allocator, tenant: TenantId, key: PayloadBindingKey) Allocator.Error![4]Data {
        return .{
            try tenantValue(arena, tenant),
            try resource(arena, key.device_profile_id),
            Db.text(@tagName(key.direction)),
            Db.int(key.fport),
        };
    }

    const filter = "tenant_id = ? AND device_profile_id = ? AND direction = ? AND fport = ?";

    const revision_reader = struct {
        pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!Revision {
            return revision(rows.db, rows.columnInt(0));
        }
    }{};

    fn current(db: *Db, arena: Allocator, params: []const Data) Fault!Result(Revision, Error) {
        const found = try collect(Revision, arena, db, "SELECT revision FROM payload_bindings WHERE " ++ filter, params, revision_reader);
        return one(Revision, found);
    }

    fn auditChange(db: *Db, arena: Allocator, tenant: TenantId, context: Context, key: PayloadBindingKey, action: []const u8, rev: Revision, fields: []const []const u8) Fault!void {
        try audit(db, arena, tenant, context, action, table, try keyText(arena, key), rev, fields);
    }

    const Times = struct { created_at: []const u8, updated_at: []const u8 };

    const times_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!Times {
            return .{ .created_at = try arena.dupe(u8, rows.columnText(0)), .updated_at = try arena.dupe(u8, rows.columnText(1)) };
        }
    }{};

    fn putBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, key: PayloadBindingKey, expected_revision: ?Revision, schema_id: []const u8, version: i64) Fault!Result(Entry, Error) {
        const params = try parameters(arena, tenant, key);
        const found = try current(db, arena, &params);
        var action: []const u8 = undefined;
        var next: Revision = undefined;
        if (expected_revision) |expected| switch (found) {
            .ok => |cur| {
                if (!cur.eql(expected)) return .{ .err = .{ .conflict = .{ .current_revision = cur } } };
                if (cur.toInt64() == std.math.maxInt(i64)) return .{ .err = .invalid_input };
                action = "update";
                next = try revision(db, cur.toInt64() + 1);
            },
            .err => |e| return .{ .err = e },
        } else switch (found) {
            .ok => |cur| return .{ .err = .{ .conflict = .{ .current_revision = cur } } },
            .err => |e| switch (e) {
                .not_found => {
                    action = "create";
                    next = first_revision;
                },
                else => return .{ .err = e },
            },
        }
        const entry = (try PayloadSchema.lookup(db, arena, tenant, schema_id, version)) orelse return .{ .err = .not_found };
        const now = int64(context.now_ms);
        const times = if (expected_revision) |expected| blk: {
            const args = [_]Data{ Db.text(schema_id), Db.int(version), revisionValue(next), now, params[0], params[1], params[2], params[3], revisionValue(expected) };
            break :blk try collect(Times, arena, db, "UPDATE payload_bindings SET schema_id = ?, " ++
                "schema_version =                       ?, revision = ?, " ++
                "updated_at = " ++ sql_time ++ " WHERE " ++ filter ++
                " AND revision = ? RETURNING created_at, updated_at", &args, times_reader);
        } else blk: {
            const args = [_]Data{ params[0], params[1], params[2], params[3], Db.text(schema_id), Db.int(version), now, now };
            break :blk try collect(Times, arena, db, "INSERT INTO payload_bindings (tenant_id, " ++
                "device_profile_id,                       direction, " ++
                "fport, schema_id, schema_version, " ++
                "created_at,                       updated_at) VALUES (?, " ++
                "?, ?, ?, ?, ?, " ++ sql_time ++ ", " ++ sql_time ++
                ") RETURNING created_at, updated_at", &args, times_reader);
        };
        const t = switch (one(Times, times)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        try auditChange(db, arena, tenant, context, key, action, next, &.{ "schema_id", "schema_version" });
        return .{ .ok = .{ .key = key, .reference = entry.reference, .revision = next, .created_at = t.created_at, .updated_at = t.updated_at } };
    }

    /// Create at revision 1 when `expected_revision` is null; an existing
    /// binding then returns `conflict`. With an expected revision, update
    /// and increment the revision on a match. A missing binding on update
    /// or a missing schema version or profile in the tenant returns
    /// `not_found`. Successful writes append an audit event in the same
    /// transaction.
    pub fn put(db: *Db, arena: Allocator, tenant: TenantId, context: Context, key: PayloadBindingKey, expected_revision: ?Revision, schema_id: []const u8, version: i64) Result(Entry, Error) {
        if (validateContext(context)) |e| return .{ .err = e };
        return protectResult(db, Entry, false, inTx(db, Result(Entry, Error), putBody, .{ db, arena, tenant, context, key, expected_revision, schema_id, version }));
    }

    const KeyedEntry = Keyed(PayloadBindingKey, Entry);

    const reference_reader = struct {
        pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault!PayloadSchemaRef {
            return payload_refs.ofRow(arena, rows, 0);
        }
    }{};

    /// The schema bound for a device's payloads on a port; null for none.
    pub fn forDevice(db: *Db, arena: Allocator, tenant: TenantId, dev_eui: Eui64, towards: PayloadBindingKey.Direction, fport: i64) Fault!?PayloadSchemaRef {
        const args = [_]Data{ try tenantValue(arena, tenant), try eui(arena, dev_eui), Db.text(@tagName(towards)), Db.int(fport) };
        const found = try collect(PayloadSchemaRef, arena, db, "SELECT s.schema_id, s.version, s.content_hash FROM devices d " ++
            "JOIN payload_bindings b ON b.tenant_id = d.tenant_id AND b.device_profile_id = d.device_profile_id " ++
            "JOIN payload_schemas s ON s.tenant_id = b.tenant_id AND s.schema_id = b.schema_id AND s.version = b.schema_version " ++
            "WHERE d.tenant_id = ? AND d.dev_eui = ? AND b.direction = ? AND b.fport = ?", &args, reference_reader);
        return if (found.len == 0) null else found[0];
    }

    const ListReader = struct {
        device_profile_id: ResourceId,
        pub fn read(self: @This(), arena: Allocator, rows: *const Db.Rows) Fault!KeyedEntry {
            const db = rows.db;
            const key = PayloadBindingKey.make(self.device_profile_id, try direction(db, rows.columnText(0)), rows.columnInt(1)) catch
                return storageFail(db, "invalid persisted management value");
            const schema_id = try arena.dupe(u8, rows.columnText(2));
            const reference = PayloadSchemaRef.make(schema_id, rows.columnInt(3), rows.columnText(4)) catch
                return storageFail(db, "invalid persisted management value");
            return .{ .key = key, .row = .{
                .key = key,
                .reference = reference,
                .revision = try revision(db, rows.columnInt(5)),
                .created_at = try arena.dupe(u8, rows.columnText(6)),
                .updated_at = try arena.dupe(u8, rows.columnText(7)),
            } };
        }
    };

    /// The key as audit events and cursors spell it, such as `profile/uplink/7`.
    pub fn keyText(arena: Allocator, key: PayloadBindingKey) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}/{d}", .{ key.device_profile_id.toString(), @tagName(key.direction), key.fport });
    }

    fn parseKey(value: []const u8) ?PayloadBindingKey {
        var parts = std.mem.splitScalar(u8, value, '/');
        const profile = ResourceId.ofString(parts.first()) catch return null;
        const towards = std.meta.stringToEnum(PayloadBindingKey.Direction, parts.next() orelse return null) orelse return null;
        const fport = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
        if (parts.next() != null) return null;
        return PayloadBindingKey.make(profile, towards, fport) catch null;
    }

    fn validKey(value: []const u8) bool {
        return parseKey(value) != null;
    }

    const Encoder = struct {
        scope: []const u8,
        fn encode(self: @This(), arena: Allocator, key: PayloadBindingKey) Allocator.Error![]const u8 {
            return encodeCursor(arena, self.scope, table, try keyText(arena, key));
        }
    };

    fn listInner(db: *Db, arena: Allocator, tenant: TenantId, device_profile_id: ResourceId, limit: i64, start: []const u8) Fault!Result(Page(Entry), Error) {
        // Before the first key: "" sorts below both directions.
        var after: struct { direction: []const u8 = "", fport: i64 = 0 } = .{};
        if (parseKey(start)) |key| {
            if (!key.device_profile_id.eql(device_profile_id)) return .{ .err = .invalid_input };
            after = .{ .direction = @tagName(key.direction), .fport = key.fport };
        }
        const args = [_]Data{ try tenantValue(arena, tenant), try resource(arena, device_profile_id), Db.text(after.direction), Db.int(after.fport), Db.int(limit + 1) };
        const rows = try collect(KeyedEntry, arena, db, "SELECT b.direction, b.fport, b.schema_id, b.schema_version, " ++
            "s.content_hash, b.revision, b.created_at, b.updated_at FROM payload_bindings b " ++
            "JOIN payload_schemas s ON s.tenant_id = b.tenant_id AND s.schema_id = b.schema_id " ++
            "AND s.version = b.schema_version WHERE b.tenant_id = ? AND b.device_profile_id = ? " ++
            "AND (b.direction, b.fport) > (?, ?) ORDER BY b.direction, b.fport LIMIT ?", &args, ListReader{ .device_profile_id = device_profile_id });
        return .{ .ok = try page(PayloadBindingKey, Entry, arena, @intCast(limit), rows, Encoder{ .scope = tenant.toString() }) };
    }

    /// List the bindings of a profile in direction and FPort order, using
    /// cursors bound to the tenant and the profile. A profile with no
    /// matching rows yields an empty page.
    pub fn list(db: *Db, arena: Allocator, tenant: TenantId, device_profile_id: ResourceId, options: ListOptions) Result(Page(Entry), Error) {
        if (options.limit < 1 or options.limit > 100) return .{ .err = .invalid_input };
        const start = switch (cursorStart(arena, 256, tenant.toString(), table, validKey, options.cursor) catch return .{ .err = .unavailable }) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        return protectResult(db, Page(Entry), false, listInner(db, arena, tenant, device_profile_id, options.limit, start));
    }

    fn deleteBody(db: *Db, arena: Allocator, tenant: TenantId, context: Context, key: PayloadBindingKey, expected: Revision) Fault!Result(void, Error) {
        const params = try parameters(arena, tenant, key);
        const cur = switch (try current(db, arena, &params)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        if (!cur.eql(expected)) return .{ .err = .{ .conflict = .{ .current_revision = cur } } };
        const args = [_]Data{ params[0], params[1], params[2], params[3], revisionValue(expected) };
        try db.run("DELETE FROM payload_bindings WHERE " ++ filter ++ " AND revision = ?", &args);
        try auditChange(db, arena, tenant, context, key, "delete", expected, &.{});
        return .{ .ok = {} };
    }

    /// Delete and audit on a revision match. Return `not_found` for a
    /// missing binding or `conflict` for a stale revision.
    pub fn delete(db: *Db, arena: Allocator, tenant: TenantId, context: Context, key: PayloadBindingKey, expected_revision: Revision) Result(void, Error) {
        if (validateContext(context)) |e| return .{ .err = e };
        return protectResult(db, void, true, inTx(db, Result(void, Error), deleteBody, .{ db, arena, tenant, context, key, expected_revision }));
    }
};

// Port of test/lns_store/management_test.ml.
const testing = std.testing;
const support = @import("test/support.zig");
const revisionOf = support.revision;
const rowCount = support.count;
const idOf = support.resourceId;
const alpha = support.tenant("alpha");
const beta = support.tenant("beta");
const third = support.tenant("third");
const revision_one = revisionOf(1);
const sample_gateway = support.eui("00112233445566aa");
/// Tables whose rows exist only with a row of a reported kind.
const implied_dependents = [_][]const u8{ "gateway_status", "device_activations", "uplink_receptions", "uplink_payload_refs", "application_events", "downlink_attempts", "payload_bindings" };

fn errorText(buf: []u8, e: Error) []const u8 {
    return switch (e) {
        .not_found => "Not_found",
        .conflict => |c| std.fmt.bufPrint(buf, "Conflict {d}", .{c.current_revision.toInt64()}) catch unreachable,
        .already_exists => "Already_exists",
        .resource_in_use => "Resource_in_use",
        .idempotency_key_reused => "Idempotency_key_reused",
        .invalid_input => "Invalid_input",
        .unavailable => "Unavailable",
    };
}

fn ok(label: []const u8, result: anytype) !@TypeOf(result.ok) {
    return switch (result) {
        .ok => |v| v,
        .err => |e| {
            var buf: [64]u8 = undefined;
            std.debug.print("{s}: {s}\n", .{ label, errorText(&buf, e) });
            return error.TestUnexpectedResult;
        },
    };
}

fn expectError(label: []const u8, expected: []const u8, result: anytype) !void {
    switch (result) {
        .ok => {
            std.debug.print("{s}: unexpectedly succeeded\n", .{label});
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            var buf: [64]u8 = undefined;
            const actual = errorText(&buf, e);
            if (!std.mem.eql(u8, expected, actual)) {
                std.debug.print("{s}: {s}\n", .{ label, actual });
                return error.TestUnexpectedResult;
            }
        },
    }
}

fn check(label: []const u8, passed: bool) !void {
    if (!passed) {
        std.debug.print("{s}\n", .{label});
        return error.TestUnexpectedResult;
    }
}

const tenant_context: Context = .{
    .key_id = idOf("operator-key"),
    .request_id = "request-001",
    .correlation_id = support.parse(domain.CorrelationId.ofInt64(1)),
    .now_ms = 1_700_000_000_321,
};

const fingerprint_a: [32]u8 = @splat('a');
const fingerprint_b: [32]u8 = @splat('b');
const create_idempotency: Idempotency = .{ .key = "create-1", .fingerprint = &fingerprint_a };

const provision: Tenant.Bootstrap = .{
    .name = "Alpha",
    .gateway_eui = sample_gateway,
    .gateway_name = "Alpha gateway",
    .net_id = "000000",
};

/// One test's database file and arena.
const Fixture = struct {
    tmp: support.TempPath = .{},
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        self.arena_state = .init(testing.allocator);
        try self.tmp.init();
    }

    fn deinit(self: *Fixture) void {
        self.tmp.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }
};

fn application(name: []const u8) Applications.Write {
    return .{ .name = name, .description = null, .enabled = true };
}

test "lns_store management bootstrap" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        const provisioned = try ok("bootstrap", Tenant.bootstrap(&db, arena, alpha, tenant_context, create_idempotency, provision));
        const profile = try ok("profile", DeviceProfiles.get(&db, arena, alpha, provisioned.device_profile_id));
        try check("published Class A OTAA profile", std.mem.eql(u8, profile.device_class, "A") and
            std.mem.eql(u8, profile.activation_mode, "OTAA") and profile.published_at != null);
        const policy = try ok("policy", NetworkPolicies.get(&db, arena, alpha, provisioned.network_policy_id));
        try check("EU868 defaults", std.mem.eql(u8, policy.region, "EU868") and policy.rx2_frequency_hz == 869525000);
        try check("bootstrap audit count", 7 == try rowCount(&db, "audit_events", alpha));
        var third_provision = provision;
        third_provision.name = "Third";
        try expectError("duplicate gateway rolls back bootstrap", "Already_exists", Tenant.bootstrap(&db, arena, third, tenant_context, create_idempotency, third_provision));
        for ([_][]const u8{ "tenants", "areas", "device_groups", "network_policies", "applications", "device_profiles", "gateways", "command_results", "audit_events" }) |table| {
            if (0 != try rowCount(&db, table, third)) {
                std.debug.print("bootstrap rollback {s}\n", .{table});
                return error.TestUnexpectedResult;
            }
        }
        try expectError("policy with dependents", "Resource_in_use", NetworkPolicies.delete(&db, arena, alpha, tenant_context, provisioned.network_policy_id, revision_one));
        try check("failed delete emits no audit", 7 == try rowCount(&db, "audit_events", alpha));
        _ = try ok("update bootstrapped tenant", Tenant.update(&db, arena, alpha, tenant_context, revision_one, .{ .name = "Changed", .enabled = false }));
    }
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        const replay = try ok("bootstrap replay after restart", Tenant.bootstrap(&db, arena, alpha, tenant_context, create_idempotency, provision));
        try check("bootstrap gateway replay", replay.gateway_eui.eql(sample_gateway));
        const row = try ok("bootstrap snapshot", Tenant.createdRow(arena, replay.tenant));
        try check("bootstrap keeps original tenant", std.mem.eql(u8, row.name, "Alpha") and row.enabled and row.revision.eql(revision_one));
        try check("bootstrap replay emits no audit", 8 == try rowCount(&db, "audit_events", alpha));
    }
}

test "lns_store management crud" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const original = blk: {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        _ = try ok("tenant alpha", Tenant.create(&db, arena, alpha, tenant_context, null, .{ .name = "Alpha", .enabled = true }));
        _ = try ok("tenant beta", Tenant.create(&db, arena, beta, tenant_context, null, .{ .name = "Beta", .enabled = true }));
        const created = try ok("create application", Applications.create(&db, arena, alpha, tenant_context, create_idempotency, idOf("app"), application("App")));
        const initial = try ok("initial snapshot", Applications.createdRow(arena, created));
        const current = try ok("initial row", Applications.get(&db, arena, alpha, created.id));
        try check("snapshot includes database timestamps", std.mem.eql(u8, initial.created_at, current.created_at) and
            std.mem.eql(u8, initial.updated_at, current.updated_at));
        try expectError("cross-tenant get", "Not_found", Applications.get(&db, arena, beta, created.id));
        try expectError("cross-tenant update", "Not_found", Applications.update(&db, arena, beta, tenant_context, created.id, revision_one, application("Other")));
        const updated = try ok("CAS update", Applications.update(&db, arena, alpha, tenant_context, created.id, revision_one, application("Updated")));
        try check("revision increment", updated.toInt64() == 2);
        const replay = try ok("replay after update", Applications.create(&db, arena, alpha, tenant_context, create_idempotency, created.id, application("App")));
        const snapshot = try ok("snapshot after update", Applications.createdRow(arena, replay));
        try check("replay retains initial revision and name", snapshot.revision.eql(revision_one) and std.mem.eql(u8, snapshot.name, "App"));
        try expectError("stale update", "Conflict 2", Applications.update(&db, arena, alpha, tenant_context, created.id, revision_one, application("Stale")));
        try expectError("stale delete", "Conflict 2", Applications.delete(&db, arena, alpha, tenant_context, created.id, revision_one));
        const row = try ok("read updated", Applications.get(&db, arena, alpha, created.id));
        try check("stale update leaves row intact", std.mem.eql(u8, row.name, "Updated"));
        try check("failed CAS emits no audit", 3 == try rowCount(&db, "audit_events", alpha));
        _ = try ok("delete application", Applications.delete(&db, arena, alpha, tenant_context, created.id, updated));
        break :blk created;
    };
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const replay = try ok("replay after delete and restart", Applications.create(&db, arena, alpha, tenant_context, create_idempotency, idOf("would-be-new"), application("App")));
    try check("same receipt", replay.id.eql(original.id) and replay.revision.eql(original.revision));
    const snapshot = try ok("snapshot after deletion", Applications.createdRow(arena, replay));
    try check("restart preserves original response", std.mem.eql(u8, snapshot.name, "App") and snapshot.revision.eql(revision_one));
    try check("replay leaves row deleted", 0 == try rowCount(&db, "applications", alpha));
    const changed: Idempotency = .{ .key = create_idempotency.key, .fingerprint = &fingerprint_b };
    try expectError("changed request before expiry", "Idempotency_key_reused", Applications.create(&db, arena, alpha, tenant_context, changed, idOf("new-app"), application("New")));
    _ = try ok("other tenant can reuse key", Applications.create(&db, arena, beta, tenant_context, create_idempotency, idOf("beta-app"), application("App")));
    var later = tenant_context;
    later.now_ms += 86_400_000;
    const fresh = try ok("key expires at 24 hours", Applications.create(&db, arena, alpha, later, changed, idOf("new-app"), application("New")));
    try check("new receipt", fresh.id.eql(idOf("new-app")));
}

fn pageNames(arena: std.mem.Allocator, page_result: anytype) ![]const []const u8 {
    const out = try arena.alloc([]const u8, page_result.items.len);
    for (out, page_result.items) |*n, row| n.* = row.name;
    return out;
}

fn expectNames(label: []const u8, actual: []const []const u8, expected: []const []const u8) !void {
    const equal = actual.len == expected.len and for (actual, expected) |a, e| {
        if (!std.mem.eql(u8, a, e)) break false;
    } else true;
    try check(label, equal);
}

test "lns_store management pages" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("create tenant", Tenant.create(&db, arena, alpha, tenant_context, null, .{ .name = "Alpha", .enabled = true }));
    _ = try ok("create tenant", Tenant.create(&db, arena, beta, tenant_context, null, .{ .name = "Beta", .enabled = true }));
    for ([_][]const u8{ "b", "d", "f" }) |name|
        _ = try ok("application for pagination", Applications.create(&db, arena, alpha, tenant_context, null, idOf(name), application(name)));
    const first = try ok("first page", Applications.list(&db, arena, alpha, .{ .limit = 1 }));
    const cursor = first.next_cursor.?;
    try expectNames("first page contains b", try pageNames(arena, first), &.{"b"});
    for ([_][]const u8{ "a", "e" }) |name|
        _ = try ok("application for pagination", Applications.create(&db, arena, alpha, tenant_context, null, idOf(name), application(name)));
    const next = try ok("continue after inserts", Applications.list(&db, arena, alpha, .{ .limit = 100, .cursor = cursor }));
    try expectNames("keyset remains stable across inserts", try pageNames(arena, next), &.{ "d", "e", "f" });
    try check("keyset last page", next.next_cursor == null);
    try expectError("cross-tenant cursor", "Invalid_input", Applications.list(&db, arena, beta, .{ .cursor = cursor }));
    try expectError("cross-repository cursor", "Invalid_input", Areas.list(&db, arena, alpha, .{ .cursor = cursor }));
    try expectError("limit zero", "Invalid_input", Applications.list(&db, arena, alpha, .{ .limit = 0 }));
    try expectError("limit > 100", "Invalid_input", Applications.list(&db, arena, alpha, .{ .limit = 101 }));
}

test "lns_store management keys" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("tenant", Tenant.create(&db, arena, alpha, tenant_context, null, .{ .name = "Alpha", .enabled = true }));
    const secret_hash = "fake\x00hash";
    const key = try ok("key creation", ApiKeys.create(&db, arena, alpha, tenant_context, null, idOf("service-key"), .{
        .user_id = null,
        .name = "Service",
        .key_prefix = "service-prefix",
        .secret_hash = secret_hash,
        .scopes_json = "[\"devices:read\"]",
        .expires_at = null,
    }));
    const metadata = try ok("key metadata", ApiKeys.get(&db, arena, alpha, key.id));
    try check("key prefix", std.mem.eql(u8, metadata.key_prefix, "service-prefix"));
    const verifier = try ok("key lookup", ApiKeys.lookupKey(&db, arena, alpha, key.id));
    try check("binary hash round trip", std.mem.eql(u8, verifier.secret_hash, secret_hash));
    try expectError("cross-tenant verifier", "Not_found", ApiKeys.lookupKey(&db, arena, beta, key.id));
    {
        var rows = try db.query("SELECT actor_id, correlation_id, detail_json FROM audit_events " ++
            "WHERE tenant_id = 'alpha' AND resource_type = 'api_keys'", &.{});
        defer rows.deinit();
        try check("one api key audit", try rows.next());
        try testing.expectEqualStrings("operator-key", rows.columnText(0));
        try testing.expectEqualStrings("request-001", rows.columnText(1));
        try testing.expectEqualStrings(
            \\{"fields":["user_id","name","key_prefix","secret_hash","scopes_json","expires_at"]}
        , rows.columnText(2));
        try check("audit includes request and key ID with field names only", !try rows.next());
    }
    const rev = try ok("revoke key", ApiKeys.revokeKey(&db, arena, alpha, tenant_context, key.id, key.revision));
    try check("revoke bumps revision", rev.toInt64() == 2);
    _ = try ok("repeat revoke", ApiKeys.revokeKey(&db, arena, alpha, tenant_context, key.id, key.revision));
    try check("one revoke audit", 3 == try rowCount(&db, "audit_events", alpha));
}

test "lns_store management operator pages" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    for ([_]domain.TenantId{ third, beta, alpha }) |t|
        _ = try ok("create tenant", Tenant.create(&db, arena, t, tenant_context, null, .{ .name = t.toString(), .enabled = true }));
    const ids = struct {
        fn of(a: std.mem.Allocator, page_result: anytype) ![]const []const u8 {
            const out = try a.alloc([]const u8, page_result.items.len);
            for (out, page_result.items) |*n, row| n.* = try a.dupe(u8, row.tenant_id.toString());
            return out;
        }
    }.of;
    const first = try ok("operator first page", Tenant.listAll(&db, arena, .{ .limit = 1 }));
    try expectNames("operator first tenant", try ids(arena, first), &.{"alpha"});
    const cursor = first.next_cursor.?;
    const next = try ok("operator next page", Tenant.listAll(&db, arena, .{ .limit = 2, .cursor = cursor }));
    try expectNames("operator sees remaining tenants", try ids(arena, next), &.{ "beta", "third" });
    try check("operator last page", next.next_cursor == null);
    const scoped = try ok("tenant scoped list", Tenant.list(&db, arena, beta, .{}));
    try expectNames("scoped list sees only its tenant", try ids(arena, scoped), &.{"beta"});
    try expectError("operator cursor rejected for scoped list", "Invalid_input", Tenant.list(&db, arena, alpha, .{ .cursor = cursor }));
    try expectError("operator list rejects invalid limit", "Invalid_input", Tenant.listAll(&db, arena, .{ .limit = 101 }));
}

test "lns_store management delete cleanup" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const boot = try ok("bootstrap for cleanup", Tenant.bootstrap(&db, arena, alpha, tenant_context, null, provision));
    try db.exec("INSERT INTO application_events (tenant_id, sequence, application_id, " ++
        "correlation_id, event_type, payload_json)\n" ++
        "           VALUES ('alpha', 1, 'alpha-app', 1, 'uplink', '{}')");
    try db.exec("INSERT INTO gateway_status (tenant_id, gateway_eui, gps_locked)\n" ++
        "           VALUES ('alpha', '00112233445566aa', 0)");
    const ops = struct {
        fn deleteApplication(d: *Db, a: std.mem.Allocator, app: domain.ResourceId) Result(void, Error) {
            return Applications.delete(d, a, alpha, tenant_context, app, revision_one);
        }
        fn deleteGateway(d: *Db, a: std.mem.Allocator) Result(void, Error) {
            return Gateways.delete(d, a, alpha, tenant_context, sample_gateway, revision_one);
        }
    };
    try expectError("profile still blocks application deletion", "Resource_in_use", ops.deleteApplication(&db, arena, boot.application_id));
    try check("blocked delete rolls back event cleanup", 1 == try rowCount(&db, "application_events", alpha));
    _ = try ok("remove profile", DeviceProfiles.delete(&db, arena, alpha, tenant_context, boot.device_profile_id, revision_one));
    try db.exec("CREATE TEMP TRIGGER reject_delete_audit BEFORE INSERT ON audit_events\n" ++
        "           WHEN NEW.action = 'delete' BEGIN SELECT RAISE(ABORT, 'test " ++
        "failure'); END");
    try expectError("gateway audit failure", "Unavailable", ops.deleteGateway(&db, arena));
    try expectError("application audit failure", "Unavailable", ops.deleteApplication(&db, arena, boot.application_id));
    for ([_][]const u8{ "gateways", "gateway_status", "applications", "application_events" }) |table| {
        if (1 != try rowCount(&db, table, alpha)) {
            std.debug.print("audit failure rolls back {s}\n", .{table});
            return error.TestUnexpectedResult;
        }
    }
    try check("failed deletions add no audit", 8 == try rowCount(&db, "audit_events", alpha));
    try db.exec("DROP TRIGGER reject_delete_audit");
    _ = try ok("delete gateway and status", ops.deleteGateway(&db, arena));
    _ = try ok("delete application and retained events", ops.deleteApplication(&db, arena, boot.application_id));
    for ([_][]const u8{ "gateways", "gateway_status", "applications", "application_events" }) |table| {
        if (0 != try rowCount(&db, table, alpha)) {
            std.debug.print("successful delete removes {s}\n", .{table});
            return error.TestUnexpectedResult;
        }
    }
    try check("successful deletes audited", 10 == try rowCount(&db, "audit_events", alpha));
}

test "lns_store management tenant dependents" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const kinds = struct {
        fn of(d: *Db, a: std.mem.Allocator, at: Context) ![]const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            for (try Tenant.dependents(d, a, alpha, at)) |dependent| try out.append(a, dependent.resource);
            return std.mem.join(a, " ", out.items);
        }
    };
    const boot = try ok("bootstrap", Tenant.bootstrap(&db, arena, alpha, tenant_context, create_idempotency, provision));
    try expectError("contents block deletion", "Resource_in_use", Tenant.delete(&db, arena, alpha, tenant_context, revision_one));
    try std.testing.expectEqualStrings("network_policy area gateway application device_group device_profile command_result", try kinds.of(&db, arena, tenant_context));

    _ = try ok("gateway", Gateways.delete(&db, arena, alpha, tenant_context, sample_gateway, revision_one));
    _ = try ok("profile", DeviceProfiles.delete(&db, arena, alpha, tenant_context, boot.device_profile_id, revision_one));
    _ = try ok("group", DeviceGroups.delete(&db, arena, alpha, tenant_context, boot.device_group_id, revision_one));
    _ = try ok("application", Applications.delete(&db, arena, alpha, tenant_context, boot.application_id, revision_one));
    _ = try ok("area", Areas.delete(&db, arena, alpha, tenant_context, boot.area_id, revision_one));
    _ = try ok("policy", NetworkPolicies.delete(&db, arena, alpha, tenant_context, boot.network_policy_id, revision_one));
    try expectError("the replayable create blocks deletion", "Resource_in_use", Tenant.delete(&db, arena, alpha, tenant_context, revision_one));
    try std.testing.expectEqualStrings("command_result", try kinds.of(&db, arena, tenant_context));

    var later = tenant_context;
    later.now_ms += 86_400_000;
    try std.testing.expectEqualStrings("", try kinds.of(&db, arena, later));
    _ = try ok("deletion after the replay window", Tenant.delete(&db, arena, alpha, later, revision_one));
}

test "lns_store management tenant dependents cover the schema" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    var rows = try db.query("SELECT DISTINCT m.name FROM sqlite_master m JOIN pragma_foreign_key_list(m.name) k " ++
        "WHERE m.type = 'table' AND k.\"table\" = 'tenants'", &.{});
    defer rows.deinit();
    var tables: usize = 0;
    while (try rows.next()) : (tables += 1) {
        const table = rows.columnText(0);
        const known = std.mem.eql(u8, table, "command_results") or
            for (implied_dependents) |name| {
                if (std.mem.eql(u8, table, name)) break true;
            } else for (Tenant.dependent_kinds) |kind| {
                if (std.mem.eql(u8, table, kind.table)) break true;
            } else false;
        if (!known) {
            std.debug.print("{s} can block a tenant's deletion but is not reported\n", .{table});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(1 + implied_dependents.len + Tenant.dependent_kinds.len, tables);
}

test "lns_store management legacy receipt" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("legacy tenant", Tenant.create(&db, arena, alpha, tenant_context, null, .{ .name = "Alpha", .enabled = true }));
    _ = try ok("seed command result", Applications.create(&db, arena, alpha, tenant_context, create_idempotency, idOf("app"), application("App")));
    try db.exec(
        \\UPDATE command_results SET result_json = '["app","1"]'
        \\          WHERE tenant_id = 'alpha' AND message_type = 'applications.create'
    );
    const receipt = try ok("legacy replay retains id and revision", Applications.create(&db, arena, alpha, tenant_context, create_idempotency, idOf("app"), application("App")));
    try check("legacy receipt identity", receipt.id.eql(idOf("app")) and receipt.revision.eql(revision_one));
    try expectError("legacy response snapshot is unavailable", "Unavailable", Applications.createdRow(arena, receipt));
    try check("legacy replay writes no audit", 2 == try rowCount(&db, "audit_events", alpha));
}

test "lns_store management snapshot redaction" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("tenant", Tenant.create(&db, arena, alpha, tenant_context, null, .{ .name = "Alpha", .enabled = true }));
    const user = try ok("create user", Users.create(&db, arena, alpha, tenant_context, create_idempotency, idOf("user"), .{
        .email = "user@example.test",
        .display_name = null,
        .password_hash = "test-verifier",
        .roles_json = "[]",
        .enabled = true,
    }));
    const snapshot = try ok("created user snapshot", Users.createdRow(arena, user));
    try check("snapshot omits password hash", std.mem.eql(u8, snapshot.password_hash, ""));
    const stored = try ok("read user", Users.get(&db, arena, alpha, user.id));
    try check("stored user keeps password hash", std.mem.eql(u8, stored.password_hash, "test-verifier"));
}
