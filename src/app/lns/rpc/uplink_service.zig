//! Retained uplink projection and RPC service scaffolding.
//! OCaml `lib/lns_rpc/uplink_service.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const DbQuery = @import("../../../lib/db/lns_storage/query.zig");
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Traffic = @import("traffic.zig").Traffic;
const TrafficRead = @import("traffic_read.zig");
const Cursor = @import("traffic_cursor.zig").TrafficCursor;
const ApiError = @import("api_error.zig").ApiError;
const ApiErrors = @import("api_error.zig");
const Codec = @import("payload_codec.zig");
const call_support = @import("call_support.zig");
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCall = @import("store_call.zig").StoreCall;
const Result = @import("compat").Result;
const Thrift = @import("thrift").wire;

const stream = "uplinks";
const select_frames = "SELECT id, dev_eui, activation_id, correlation_id, dev_addr, fcnt_up, fport, confirmed, phy_payload, application_payload, received_at FROM uplink_frames WHERE tenant_id = ? ";
fn columnInt32(rows: *const Db.Rows, index: usize) i32 {
    return @intCast(rows.columnInt(index));
}

fn receptionRows(db: *Db, arena: Allocator, tenant: []const u8, id: i64) anyerror![]const Traffic.UplinkReception {
    var rows = try db.query("SELECT gateway_eui, concentrator_tmst, frequency_hz, data_rate, rssi, snr, received_at, station_xtime, station_rctx FROM uplink_receptions WHERE tenant_id = ? AND uplink_id = ? ORDER BY snr DESC, rssi DESC, received_at, gateway_eui", &.{ Db.text(tenant), Db.int(id) });
    defer rows.deinit();
    var out: std.ArrayList(Traffic.UplinkReception) = .empty;
    while (try rows.next()) {
        const received = TrafficRead.timestamp(db, rows.columnText(6)) catch return error.StorageFailed;
        try out.append(arena, .{
            .gateway_eui = try arena.dupe(u8, rows.columnText(0)),
            .concentrator_tmst = TrafficRead.optional(i64, &rows, 1, Db.Rows.columnInt),
            .frequency_hz = rows.columnInt(2),
            .data_rate = try arena.dupe(u8, rows.columnText(3)),
            .coding_rate = null,
            .channel = null,
            .rssi = if (TrafficRead.optional(f64, &rows, 4, Db.Rows.columnDouble)) |v| TrafficRead.rssi(v) else null,
            .snr = TrafficRead.optional(f64, &rows, 5, Db.Rows.columnDouble),
            .received_at = received,
            .station_xtime = TrafficRead.optional(i64, &rows, 7, Db.Rows.columnInt),
            .station_rctx = TrafficRead.optional(i64, &rows, 8, Db.Rows.columnInt),
        });
    }
    return out.items;
}

fn project(db: *Db, arena: Allocator, tenant: []const u8, rows: *const Db.Rows) anyerror!Traffic.Uplink {
    const id = rows.columnInt(0);
    const received = TrafficRead.timestamp(db, rows.columnText(10)) catch return error.StorageFailed;
    const address = domain.DevAddr.ofInt64(rows.columnInt(4)) catch return error.StorageFailed;
    const dev_addr = address.toString();
    const confirmed = rows.columnInt(7) != 0;
    const receptions = try receptionRows(db, arena, tenant, id);
    return .{
        .id = try std.fmt.allocPrint(arena, "{d}", .{id}),
        .tenant_id = try arena.dupe(u8, tenant),
        .dev_eui = try arena.dupe(u8, rows.columnText(1)),
        .activation_id = try std.fmt.allocPrint(arena, "{d}", .{rows.columnInt(2)}),
        .correlation_id = try std.fmt.allocPrint(arena, "{d}", .{rows.columnInt(3)}),
        .dev_addr = try arena.dupe(u8, &dev_addr),
        .mtype = if (confirmed) .CONFIRMED_DATA_UP else .UNCONFIRMED_DATA_UP,
        .fcnt_up = rows.columnInt(5),
        .fport = TrafficRead.optional(i32, rows, 6, columnInt32),
        .confirmed = confirmed,
        .phy_payload = try arena.dupe(u8, rows.columnBlob(8)),
        .application_payload = if (rows.isNull(9)) null else try arena.dupe(u8, rows.columnBlob(9)),
        .received_at = received,
        .receptions = receptions,
        .payload_decode = null,
    };
}

/// Adds the decoded payloads, and returns how many of the uplinks the reply
/// has room for: at least one.
fn addDecoded(db: *Db, arena: Allocator, tenant: domain.TenantId, uplinks: []Cursor.Row(Traffic.Uplink)) anyerror!usize {
    const ids = try arena.alloc(i64, uplinks.len);
    for (uplinks, ids) |row, *id| id.* = try std.fmt.parseInt(i64, row.id, 10);
    const refs = switch (Store.Management.PayloadSchema.refsForUplinks(db, arena, tenant, ids)) {
        .ok => |refs| refs,
        .err => return error.StorageFailed,
    };
    var decoder: Codec.Decoder = .{ .db = db, .arena = arena, .tenant = tenant };
    for (uplinks, ids, 0..) |*row, id, count| {
        const payload = row.item.application_payload orelse continue;
        const reference = for (refs) |ref| {
            if (ref.uplink_id == id) break ref.reference;
        } else null;
        row.item.payload_decode = try decoder.decode(reference, payload) orelse return count;
    }
    return uplinks.len;
}

pub const Read = struct {
    pub fn one(db: *Db, arena: Allocator, tenant_id: domain.TenantId, id: i64) anyerror!?Traffic.Uplink {
        const tenant = tenant_id.toString();
        var rows = try db.query(select_frames ++ "AND id = ?", &.{ Db.text(tenant), Db.int(id) });
        defer rows.deinit();
        if (!try rows.next()) return null;
        const item = try project(db, arena, tenant, &rows);
        if (try rows.next()) return error.Corrupt;
        var found = [_]Cursor.Row(Traffic.Uplink){.{ .time = "", .id = item.id, .item = item }};
        _ = try addDecoded(db, arena, tenant_id, &found);
        return found[0].item;
    }

    pub fn page(db: *Db, arena: Allocator, cursors: *const Cursor, tenant_id: domain.TenantId, request: ?*const Common.PageRequest) anyerror!Result(Cursor.Finished(Traffic.Uplink), ApiError) {
        const tenant = tenant_id.toString();
        const parsed = try cursors.page(arena, stream, tenant, request);
        if (parsed == .err) return .{ .err = parsed.err };
        const position = parsed.ok.position;
        const args = [_]Db.Data{ Db.text(tenant), if (position) |p| Db.text(p.time) else .null, if (position) |p| Db.text(p.time) else .null, if (position) |p| Db.text(p.id) else .null, Db.int(@intCast(parsed.ok.limit + 1)) };
        const reader = struct {
            db: *Db,
            tenant: []const u8,
            pub fn read(self: @This(), allocator: Allocator, rows: *const Db.Rows) DbQuery.Fault!Cursor.Row(Traffic.Uplink) {
                const time = try allocator.dupe(u8, rows.columnText(10));
                const id = try std.fmt.allocPrint(allocator, "{d}", .{rows.columnInt(0)});
                return .{ .time = time, .id = id, .item = project(self.db, allocator, self.tenant, rows) catch return DbQuery.storageFail(self.db, "invalid uplink row") };
            }
        }{ .db = db, .tenant = tenant };
        const rows = DbQuery.collect(Cursor.Row(Traffic.Uplink), arena, db, select_frames ++ "AND (? IS NULL OR (received_at, id) < (?, CAST(? AS INTEGER))) ORDER BY received_at DESC, id DESC LIMIT ?", &args, reader) catch return .{ .err = .{ .unavailable = .storage_unavailable } };
        const uplinks = try arena.dupe(Cursor.Row(Traffic.Uplink), rows);
        const room = try addDecoded(db, arena, tenant_id, uplinks[0..@min(parsed.ok.limit, uplinks.len)]);
        const finished = try cursors.finish(Traffic.Uplink, arena, stream, tenant, @min(parsed.ok.limit, room), uplinks);
        return .{ .ok = finished };
    }
};

const Method = enum { list, get };
const rpc_names = .{ .list = "listUplinks", .get = "getUplink" };
const Response = union(enum) { page: Traffic.UplinkPage, uplink: Traffic.Uplink };
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    cursors: *Cursor,
};

pub const Handler = struct {
    service: *Service,
    pub fn listUplinks(self: *Handler, reply: anytype, args: Traffic.UplinkService.listUplinks_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .list, args) orelse return;
        state.page = own.page;
        state.begin();
    }
    pub fn getUplink(self: *Handler, reply: anytype, args: Traffic.UplinkService.getUplink_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .get, args) orelse return;
        state.raw_id = own.uplink_id;
        state.begin();
    }
};

fn CallState(comptime Call: type) type {
    return struct {
        const Self = @This();
        const Support = call_support.Lifecycle(Self, .{ .Response = Response, .Declared = Declared, .Rpc = Traffic.UplinkService, .Dispatcher = Traffic.UplinkService.AsyncDispatcher(Handler, Call) }, rpc_names);
        const Operation = Request.Operation(*Self, Response, Declared);
        const StoreResult = Result(Response, ApiError);
        const StoreOperation = StoreCall.Operation(*Self, StoreResult, Store.Management.Error);
        service: *Service,
        responder: Thrift.Rpc.Responder(Call),
        method: Method,
        arena_state: std.heap.ArenaAllocator,
        operation: Operation = undefined,
        storage: StoreOperation = undefined,
        request_context: ?*const Common.RequestContext = null,
        page: ?*const Common.PageRequest = null,
        raw_id: ?[]const u8 = null,
        id: ?i64 = null,
        authorized: ?RequestContext.Authorized = null,
        handler_done: ?Operation.HandlerDone = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        completed: bool = false,

        const arena = Support.arena;
        const startStore = Support.startStore;
        const finishStore = Support.finishStore;
        const finishApi = Support.finishApi;
        const sendOk = Support.sendOk;
        fn begin(self: *Self) void {
            Support.begin(self, .tenant_scoped, .uplinks_read, null);
        }
        pub fn run(self: *Self) Allocator.Error!void {
            if (self.method == .list) {
                const parsed = try self.service.cursors.page(self.arena(), stream, self.authorized.?.tenant.toString(), self.page);
                if (parsed == .err) return self.finishApi(parsed.err);
            } else {
                const value = self.raw_id orelse return self.finishApi(ApiError.invalidArg("uplink_id", "missing"));
                if (value.len == 0) return self.finishApi(ApiError.invalidArg("uplink_id", "malformed"));
                for (value) |c| if (c < '0' or c > '9') return self.finishApi(ApiError.invalidArg("uplink_id", "malformed"));
                const parsed_id = std.fmt.parseInt(i64, value, 10) catch return self.finishApi(ApiError.invalidArg("uplink_id", "malformed"));
                if (parsed_id <= 0 or !std.mem.eql(u8, value, try std.fmt.allocPrint(self.arena(), "{d}", .{parsed_id}))) return self.finishApi(.{ .not_found = .{ .resource = "uplink", .id = value } });
                self.id = parsed_id;
            }
            self.startStore(.read);
        }
        pub fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            if (self.method == .get) {
                const result = Read.one(db, self.arena(), self.authorized.?.tenant, self.id.?) catch return error.StorageFailed;
                return .{ .ok = if (result) |uplink| .{ .ok = .{ .uplink = uplink } } else .{ .err = .{ .not_found = .{ .resource = "uplink", .id = self.raw_id.? } } } };
            }
            const result = Read.page(db, self.arena(), self.service.cursors, self.authorized.?.tenant, self.page) catch return error.StorageFailed;
            return .{ .ok = switch (result) {
                .ok => |page| .{ .ok = .{ .page = .{ .uplinks = page.items, .next_cursor = page.next_cursor } } },
                .err => |err| .{ .err = err },
            } };
        }
        pub fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "uplink", .id = "", .field = "uplink" }, err);
        }
        pub fn storageDone(self: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            self.finishStore(result catch .{ .err = .{ .unavailable = .storage_unavailable } });
        }
        pub fn sendResponse(self: *Self, value: Response) void {
            switch (self.method) {
                .list => self.sendOk(.list, value.page),
                .get => self.sendOk(.get, value.uplink),
            }
        }
    };
}

const testing = std.testing;
const store_support = @import("../store/test/support.zig");
const schema_support = @import("../store/test/schema_support.zig");

test "uplinks carry their payload decoded with the schema they arrived under" {
    var path: store_support.TempPath = .{};
    try path.init();
    defer path.deinit();
    var db = try store_support.openDb(path.path);
    defer db.close();
    try db.exec(schema_support.fixture);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tenant = store_support.tenant("alpha");
    try Codec.fixture(&db, arena, tenant);
    try schema_support.insertSessionKeys(&db);
    // 1: no port. 2: decoded. 3: too short. 4: no schema.
    for ([_]struct { port: ?i64, payload: ?[]const u8, schema: bool }{
        .{ .port = null, .payload = null, .schema = false },
        .{ .port = 7, .payload = "\x00\xd7", .schema = true },
        .{ .port = 7, .payload = "x", .schema = true },
        .{ .port = 7, .payload = "\x00\xd7", .schema = false },
    }, 1..) |frame, id| {
        try db.run("INSERT INTO uplink_frames (id,tenant_id,dev_eui,activation_id,correlation_id,dev_addr,fcnt_up,fport,confirmed,phy_payload,application_payload,received_at) " ++
            "SELECT ?1,tenant_id,dev_eui,activation_id,?1,dev_addr,?1,?2,0,x'00',?3,'2026-01-01 00:00:00.000' FROM device_activations WHERE tenant_id = 'alpha'", &.{ Db.int(@intCast(id)), if (frame.port) |port| Db.int(port) else .null, if (frame.payload) |payload| .{ .blob = payload } else .null });
        if (frame.schema) try db.run("INSERT INTO uplink_payload_refs (tenant_id,uplink_id,schema_id,schema_version) VALUES ('alpha',?,'tank',1)", &.{Db.int(@intCast(id))});
    }

    const cursors: Cursor = try .init(&@as([32]u8, @splat('k')));
    const page = (try Read.page(&db, arena, &cursors, tenant, null)).ok;
    try testing.expectEqual(4, page.items.len);
    try testing.expectEqual(.NO_SCHEMA, page.items[0].payload_decode.?.status);
    const failed = page.items[1].payload_decode.?;
    try testing.expectEqual(.FAILED, failed.status);
    try testing.expectEqualStrings("truncated", failed.@"error".?.code);
    try testing.expectEqual(null, page.items[3].payload_decode);

    const decoded = (try Read.one(&db, arena, tenant, 2)).?.payload_decode.?;
    try testing.expectEqualDeep(page.items[2].payload_decode.?, decoded);
    try testing.expectEqual(.DECODED, decoded.status);
    try testing.expectEqualStrings("tank", decoded.schema.?.schema_id);
    try testing.expectEqual(215, decoded.values.?[0].integer_value);
    try testing.expectEqualStrings("21.5", decoded.values.?[0].normalized_decimal.?);
}
