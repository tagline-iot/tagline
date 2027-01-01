//! Port of `test/lns_store/schema_test.ml`, payload sections:
//! `check_payload_registry`, `check_payload_bindings` and
//! `check_payload_refs`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const wiretype = @import("../../../../lib/wiretype.zig");
const store = @import("../../store.zig");
const payload_refs = @import("../payload_refs.zig");
const domain = @import("../../domain.zig");
const support = @import("support.zig");
const s = @import("schema_support.zig");
const check = support.check;
const ok = support.ok;
const Management = store.Management;
const Registry = store.PayloadSchema;
const Binding = store.PayloadBinding;
const DownlinkTx = store.DownlinkTx;
const UplinkTx = store.UplinkTx;
const PayloadSchemaRef = domain.PayloadSchemaRef;
const Revision = domain.Revision;

const Fixture = struct {
    tmp: support.TempPath = .{},
    arena_state: std.heap.ArenaAllocator = .init(testing.allocator),

    fn init(self: *Fixture) !void {
        try self.tmp.init();
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.tmp.deinit();
    }
};

fn descriptor(arena: Allocator, id: []const u8, version: i64, field: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena,
        \\{{"format":"wiretype/1","id":"{s}","version":{d},"byte_order":"big","max_length":1,"fields":[{{"name":"{s}","type":{{"kind":"bool"}}}}]}}
    , .{ id, version, field });
}

fn parseSchema(arena: Allocator, text: []const u8) !*const wiretype.Schema {
    const schema = try arena.create(wiretype.Schema);
    schema.* = switch (try wiretype.Schema.ofString(arena, text)) {
        .ok => |v| v,
        .err => {
            std.debug.print("invalid fixture descriptor: {s}\n", .{text});
            return error.InvalidFixture;
        },
    };
    return schema;
}

fn context(request_id: []const u8, now_ms: i64) Management.Context {
    return .{
        .key_id = support.resourceId("key"),
        .request_id = request_id,
        .correlation_id = support.parse(domain.CorrelationId.ofInt64(42)),
        .now_ms = now_ms,
    };
}

fn isSchemaErr(result: anytype, comptime tag: std.meta.Tag(Registry.SchemaError)) bool {
    return result == .err and result.err == tag;
}

fn isErr(result: anytype, comptime tag: std.meta.Tag(Management.Error)) bool {
    return result == .err and result.err == tag;
}

fn expectCells(arena: Allocator, db: *Db, label: []const u8, sql: []const u8, args: []const Db.Data, expected: []const u8) !void {
    const actual = try support.cells(arena, db, sql, args);
    if (!std.mem.eql(u8, actual, expected)) {
        std.debug.print("{s}:\n  got      {s}\n  expected {s}\n", .{ label, actual, expected });
        return error.CheckFailed;
    }
}

test "lns_store schema: payload schema registry" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const ctx = context("schema-register", 1000);
    const first = try parseSchema(arena, try descriptor(arena, "sensor.v1", 1, "value"));
    const second = try parseSchema(arena, try descriptor(arena, "sensor.v1", 2, "value"));
    const conflicting = try parseSchema(arena, try descriptor(arena, "sensor.v1", 1, "other"));
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);

    const registered = try ok("register schema", try Registry.register(&db, arena, s.alpha, ctx, null, null, first));
    const canonical = wiretype.Canonical.toString(first);
    const hash = wiretype.Canonical.contentHash(first);
    const persisted = try support.cells(arena, &db, "SELECT descriptor, content_hash FROM payload_schemas WHERE " ++
        "tenant_id = 'alpha' AND schema_id = 'sensor.v1' AND version = 1", &.{});
    try check("canonical text and hash persisted", std.mem.eql(u8, persisted, try std.fmt.allocPrint(arena, "'{s}','{s}';", .{ canonical, &hash })));

    const replay = try ok("replay at quota", try Registry.register(&db, arena, s.alpha, context("schema-register", 2000), null, 1, try parseSchema(arena, canonical)));
    try check("replay keeps the original identity and timestamp", std.mem.eql(u8, &replay.reference.content_hash, &hash) and
        std.mem.eql(u8, replay.created_at, registered.created_at));
    const conflict = try Registry.register(&db, arena, s.alpha, ctx, null, 1, conflicting);
    try check("different content conflicts even at quota", conflict == .err and conflict.err == .conflict and conflict.err.conflict == .immutable_version);
    try check("new version exceeds tenant quota", isSchemaErr(try Registry.register(&db, arena, s.alpha, ctx, null, 1, second), .quota_exceeded));
    try check("other tenant cannot find the schema", isSchemaErr(Registry.find(&db, arena, s.beta, "sensor.v1", 1), .not_found));
    _ = try ok("other tenant has its own quota", try Registry.register(&db, arena, s.beta, ctx, null, 1, conflicting));
    try support.expectConstraint(&db, "schema even rejects no-op SQL updates", "CONSTRAINT: immutable payload schema version", "UPDATE payload_schemas SET descriptor = descriptor WHERE tenant_id = " ++
        "'alpha'");
    try expectCells(arena, &db, "replay, conflict and quota do not append an audit event", "SELECT actor_id, resource_id, resource_revision, correlation_id " ++
        "FROM audit_events WHERE tenant_id = 'alpha' AND resource_type = " ++
        "'payload_schemas' AND action = 'register' AND result = 'success'", &.{}, "'key','sensor.v1',1,'schema-register';");
    try db.exec("CREATE TEMP TRIGGER reject_schema_audit BEFORE INSERT ON audit_events " ++
        "BEGIN SELECT RAISE(ABORT, 'test audit failure'); END");
    try check("audit failure rolls registration back", isSchemaErr(try Registry.register(&db, arena, s.alpha, ctx, null, null, second), .unavailable) and
        isSchemaErr(Registry.find(&db, arena, s.alpha, "sensor.v1", 2), .not_found));
    try db.exec("DROP TRIGGER reject_schema_audit");
    _ = try ok("register second version", try Registry.register(&db, arena, s.alpha, ctx, null, 2, second));
    const loaded = try ok("find registered schema", Registry.find(&db, arena, s.alpha, "sensor.v1", 2));
    try check("find reconstitutes the validated schema", std.mem.eql(u8, wiretype.Canonical.toString(&loaded.schema), wiretype.Canonical.toString(second)));

    const first_page = try ok("first page", Registry.list(&db, arena, s.alpha, .{ .limit = 1 }));
    const cursor = first_page.next_cursor orelse return error.ExpectedCursor;
    const second_page = try ok("second page", Registry.list(&db, arena, s.alpha, .{ .limit = 1, .cursor = cursor }));
    try check("page advances by version within the same schema ID", first_page.items.len == 1 and first_page.items[0].reference.version == 1 and
        second_page.items.len == 1 and second_page.items[0].reference.version == 2 and second_page.next_cursor == null);
    try check("cursor is tenant-bound", isSchemaErr(Registry.list(&db, arena, s.beta, .{ .cursor = cursor }), .invalid_input));

    var digest: [32]u8 = @splat(1);
    const key: Management.Idempotency = .{ .key = "retry-1", .fingerprint = &digest };
    const keyed = try ok("register with a key", try Registry.register(&db, arena, s.beta, ctx, key, null, second));
    const again = try ok("replay with the key", try Registry.register(&db, arena, s.beta, context("schema-register", 5000), key, null, second));
    try check("a replay returns the registered version", again.reference.eql(keyed.reference) and std.mem.eql(u8, again.created_at, keyed.created_at));
    digest[0] = 2;
    try check("a key cannot be used for another request", isSchemaErr(try Registry.register(&db, arena, s.beta, ctx, key, null, first), .idempotency_key_reused));
    try db.exec("INSERT INTO payload_schemas SELECT tenant_id, schema_id, 3, format, " ++
        "content_hash, '{}', created_at, created_by_key_id FROM " ++
        "payload_schemas WHERE tenant_id = 'alpha' AND version = 1");
    try check("corrupt persisted descriptor fails find and list", isSchemaErr(Registry.find(&db, arena, s.alpha, "sensor.v1", 3), .unavailable) and
        isSchemaErr(Registry.list(&db, arena, s.alpha, .{}), .unavailable));
}

test "a page of large schemas is cut to fit an RPC reply" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);
    const count = 12;
    var largest: usize = 0;
    for (1..count + 1) |version| {
        const schema = try parseSchema(arena, try largeDescriptor(arena, version));
        largest = @max(largest, wiretype.Canonical.toString(schema).len);
        _ = try ok("register a large schema", try Registry.register(&db, arena, s.alpha, context("large", 1000), null, null, schema));
    }
    try testing.expect(largest > 50_000);

    var cursor: ?[]const u8 = null;
    var pages: usize = 0;
    var seen: usize = 0;
    while (true) {
        const found = try ok("list large schemas", Registry.list(&db, arena, s.alpha, .{ .limit = 100, .cursor = cursor }));
        pages += 1;
        var bytes: usize = 0;
        for (found.items) |entry| {
            seen += 1;
            try testing.expectEqual(@as(i64, @intCast(seen)), entry.reference.version);
            bytes += wiretype.Canonical.toString(&entry.schema).len;
        }
        try testing.expect(bytes <= 512 * 1024);
        cursor = found.next_cursor orelse break;
    }
    try testing.expectEqual(count, seen);
    try testing.expectEqual(2, pages);
}

fn largeDescriptor(arena: Allocator, version: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{{\"format\":\"wiretype/1\",\"id\":\"large\",\"version\":{d},\"byte_order\":\"big\",\"max_length\":200,\"fields\":[", .{version});
    for (0..180) |i| {
        if (i > 0) try out.append(arena, ',');
        try out.print(arena, "{{\"name\":\"f{d}\",\"type\":{{\"kind\":\"uint\",\"bits\":8}},\"description\":\"{s}\"}}", .{ i, @as([250]u8, @splat('x')) });
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}

fn bindingEql(a: Binding.Entry, b: Binding.Entry) bool {
    return a.key.device_profile_id.eql(b.key.device_profile_id) and a.key.direction == b.key.direction and
        a.key.fport == b.key.fport and a.reference.eql(b.reference) and a.revision.eql(b.revision) and
        std.mem.eql(u8, a.created_at, b.created_at) and std.mem.eql(u8, a.updated_at, b.updated_at);
}

fn listIs(result: anytype, expected: []const Binding.Entry) bool {
    if (result != .ok or result.ok.items.len != expected.len or result.ok.next_cursor != null) return false;
    for (result.ok.items, expected) |x, y| if (!bindingEql(x, y)) return false;
    return true;
}

fn isConflict(result: anytype, current: Revision) bool {
    return result == .err and result.err == .conflict and result.err.conflict.current_revision.eql(current);
}

test "lns_store schema: payload bindings" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const profile = support.resourceId("profile");
    const key = try domain.PayloadBinding.make(profile, .uplink, 7);
    const ctx = context("binding-create", 1000);
    const schema_id = "binding-test";
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);
    try db.exec("DELETE FROM devices WHERE tenant_id = 'alpha'");
    const Reg = struct {
        fn register(a: Allocator, d: *Db, tenant: domain.TenantId, version: i64, field: []const u8) !Registry.Entry {
            const schema = try parseSchema(a, try descriptor(a, schema_id, version, field));
            return ok("register binding schema", try Registry.register(d, a, tenant, context("binding-create", 1000), null, null, schema));
        }
    };
    const first = try Reg.register(arena, &db, s.alpha, 1, "value");
    const second = try Reg.register(arena, &db, s.alpha, 2, "value");
    const beta_schema = try Reg.register(arena, &db, s.beta, 1, "other");

    try check("missing tenant-local profile", isErr(Binding.put(&db, arena, s.beta, ctx, key, null, schema_id, 1), .not_found));
    try check("missing schema version", isErr(Binding.put(&db, arena, s.alpha, ctx, key, null, schema_id, 3), .not_found));
    const created = try ok("create binding", Binding.put(&db, arena, s.alpha, ctx, key, null, schema_id, 1));
    const first_revision = created.revision;
    try check("creation returns revision 1 and the pinned schema", first_revision.toInt64() == 1 and
        created.reference.eql(first.reference) and std.mem.eql(u8, created.created_at, created.updated_at));
    try check("create cannot replace an existing binding", isConflict(Binding.put(&db, arena, s.alpha, ctx, key, null, schema_id, 2), first_revision));
    try check("other tenant cannot list, update or delete an existing binding", listIs(Binding.list(&db, arena, s.beta, profile, .{}), &.{}) and
        isErr(Binding.put(&db, arena, s.beta, ctx, key, first_revision, schema_id, 1), .not_found) and
        isErr(Binding.delete(&db, arena, s.beta, ctx, key, first_revision), .not_found));
    try db.exec(
        \\INSERT INTO network_policies (id,tenant_id,name,net_id) VALUES ('beta-eu','beta','EU','000000');
        \\          INSERT INTO applications (id,tenant_id,name) VALUES ('beta-app','beta','App');
        \\          INSERT INTO device_groups (id,tenant_id,network_policy_id,name) VALUES ('beta-group','beta','beta-eu','Group');
        \\          INSERT INTO device_profiles (id,tenant_id,group_id,application_id,name)
        \\            VALUES ('beta-profile','beta','beta-group','beta-app','Profile');
    );
    const beta_profile = support.resourceId("beta-profile");
    const beta_key = try domain.PayloadBinding.make(beta_profile, .uplink, 7);
    try check("another tenant's schema version cannot satisfy put", isErr(Binding.put(&db, arena, s.beta, ctx, beta_key, null, schema_id, 2), .not_found));
    const beta_entry = try ok("create binding in beta", Binding.put(&db, arena, s.beta, ctx, beta_key, null, schema_id, 1));
    try check("listing joins only the tenant-local schema and filters by profile", beta_entry.reference.eql(beta_schema.reference) and
        listIs(Binding.list(&db, arena, s.beta, beta_profile, .{}), &.{beta_entry}) and
        listIs(Binding.list(&db, arena, s.alpha, profile, .{}), &.{created}) and
        listIs(Binding.list(&db, arena, s.alpha, support.resourceId("other"), .{}), &.{}));

    const update_ctx = context("binding-update", 2000);
    const updated = try ok("update binding", Binding.put(&db, arena, s.alpha, update_ctx, key, first_revision, schema_id, 2));
    try check("CAS updates the target and timestamps", updated.revision.toInt64() == 2 and
        updated.reference.eql(second.reference) and std.mem.eql(u8, updated.created_at, created.created_at) and
        std.mem.order(u8, updated.updated_at, created.updated_at) == .gt and
        listIs(Binding.list(&db, arena, s.alpha, profile, .{}), &.{updated}));
    const towards_device = try ok("bind the other direction", Binding.put(&db, arena, s.alpha, ctx, try domain.PayloadBinding.make(profile, .downlink, 200), null, schema_id, 1));
    const second_port = try ok("bind another port", Binding.put(&db, arena, s.alpha, ctx, try domain.PayloadBinding.make(profile, .uplink, 10), null, schema_id, 1));
    const page = try ok("first page", Binding.list(&db, arena, s.alpha, profile, .{ .limit = 2 }));
    const cursor = page.next_cursor orelse return error.ExpectedCursor;
    try check("pages are in direction and FPort order", page.items.len == 2 and bindingEql(page.items[0], towards_device) and bindingEql(page.items[1], updated) and
        listIs(Binding.list(&db, arena, s.alpha, profile, .{ .limit = 2, .cursor = cursor }), &.{second_port}));
    try check("a cursor is bound to its tenant and profile", isErr(Binding.list(&db, arena, s.beta, profile, .{ .cursor = cursor }), .invalid_input) and
        isErr(Binding.list(&db, arena, s.alpha, support.resourceId("other"), .{ .cursor = cursor }), .invalid_input));
    try db.exec("DELETE FROM payload_bindings WHERE fport IN (10, 200); DELETE FROM audit_events WHERE resource_id IN ('profile/downlink/200', 'profile/uplink/10')");
    try check("stale CAS put", isConflict(Binding.put(&db, arena, s.alpha, ctx, key, first_revision, schema_id, 1), updated.revision));
    try check("stale CAS delete", isConflict(Binding.delete(&db, arena, s.alpha, ctx, key, first_revision), updated.revision));
    const delete_schema = "DELETE FROM payload_schemas WHERE tenant_id = 'alpha' AND schema_id = " ++
        "'binding-test' AND version = 2";
    const delete_profile = "DELETE FROM device_profiles WHERE tenant_id = 'alpha' AND id = " ++
        "'profile'";
    try support.expectConstraint(&db, "binding protects its schema version", "CONSTRAINT: FOREIGN KEY", delete_schema);
    try support.expectConstraint(&db, "binding protects its profile", "CONSTRAINT: FOREIGN KEY", delete_profile);
    try db.exec("CREATE TEMP TRIGGER reject_binding_audit BEFORE INSERT ON " ++
        "audit_events BEGIN SELECT RAISE(ABORT, 'test audit failure'); END");
    const delete_ctx = context("binding-delete", 3000);
    try check("audit failure rolls back both CAS operations", isErr(Binding.put(&db, arena, s.alpha, ctx, key, updated.revision, schema_id, 1), .unavailable) and
        isErr(Binding.delete(&db, arena, s.alpha, delete_ctx, key, updated.revision), .unavailable) and
        listIs(Binding.list(&db, arena, s.alpha, profile, .{}), &.{updated}));
    try db.exec("DROP TRIGGER reject_binding_audit");
    try ok("delete binding", Binding.delete(&db, arena, s.alpha, delete_ctx, key, updated.revision));
    try check("delete leaves other tenants untouched", listIs(Binding.list(&db, arena, s.alpha, profile, .{}), &.{}) and
        listIs(Binding.list(&db, arena, s.beta, beta_profile, .{}), &.{beta_entry}));
    try db.exec(delete_schema);
    try db.exec(delete_profile);
    try expectCells(arena, &db, "audit records exactly the successful binding writes", "SELECT action, actor_id, resource_id, resource_revision, " ++
        "correlation_id FROM audit_events WHERE tenant_id = 'alpha' AND " ++
        "resource_type = 'payload_bindings' AND result = 'success' ORDER BY " ++
        "created_at", &.{}, "'create','key','profile/uplink/7',1,'binding-create';" ++
        "'update','key','profile/uplink/7',2,'binding-update';" ++
        "'delete','key','profile/uplink/7',2,'binding-delete';");
}

const Uplinks = struct {
    arena: Allocator,
    db: *Db,

    fn accept(self: Uplinks, phy_payload: []const u8, fcnt: i64, correlation: i64, payload: ?UplinkTx.ApplicationPayload) !UplinkTx.Accepted {
        var fr = try s.frame(self.arena, fcnt, correlation);
        fr.phy_payload = phy_payload;
        fr.application_payload = payload;
        fr.acknowledgment = .unconfirmed;
        var reception = s.rx;
        reception.phy_payload = phy_payload;
        const version = (try s.load(self.arena, self.db)).version;
        return UplinkTx.accept(self.db, self.arena, null, s.alpha, .{ .id = s.activation, .expected_version = version }, fr, &.{reception});
    }

    fn commit(self: Uplinks, fcnt: i64, correlation: i64, payload: ?UplinkTx.ApplicationPayload) !i64 {
        return (try ok("accept uplink", self.accept(s.rx.phy_payload, fcnt, correlation, payload))).uplink_id;
    }
};

fn refsAre(result: anytype, expected: []const Registry.UplinkRef) bool {
    if (result != .ok or result.ok.len != expected.len) return false;
    for (result.ok, expected) |x, y| if (x.uplink_id != y.uplink_id or !x.reference.eql(y.reference)) return false;
    return true;
}

fn downlinkRequest(correlation: i64) DownlinkTx.Request {
    return .{
        .correlation_id = support.parse(domain.CorrelationId.ofInt64(correlation)),
        .dev_eui = s.dev_eui,
        .fport = 5,
        .payload = "\x01",
        .priority = .normal,
        .expires_at_ms = null,
    };
}

fn schemaIs(result: anytype, expected: ?PayloadSchemaRef) bool {
    const actual = (result catch return false) orelse return expected == null;
    return if (expected) |e| actual.eql(e) else false;
}

test "lns_store schema: uplink and downlink payload schema refs" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);
    try s.insertSessionKeys(&db);
    const profile = support.resourceId("profile");
    var ctx = context("schema-ref-test", 1000);
    ctx.correlation_id = (try s.frame(arena, 0, 42)).correlation_id;
    const schema_id = "telemetry";
    const Reg = struct {
        fn register(a: Allocator, d: *Db, c: Management.Context, tenant: domain.TenantId, version: i64) !PayloadSchemaRef {
            const schema = try parseSchema(a, try descriptor(a, "telemetry", version, "value"));
            return (try ok("register schema", try Registry.register(d, a, tenant, c, null, null, schema))).reference;
        }
    };
    const v1 = try Reg.register(arena, &db, ctx, s.alpha, 1);
    const v2 = try Reg.register(arena, &db, ctx, s.alpha, 2);
    const beta_only = try Reg.register(arena, &db, ctx, s.beta, 3);
    const key = try domain.PayloadBinding.make(profile, .uplink, 5);
    const up: Uplinks = .{ .arena = arena, .db = &db };
    const payload: UplinkTx.ApplicationPayload = .{ .port = 5, .payload = "\x01" };

    const unbound = try up.commit(0, 200, payload);
    const first = try ok("bind schema", Binding.put(&db, arena, s.alpha, ctx, key, null, schema_id, 1));
    const pinned_v1 = try up.commit(1, 201, payload);
    _ = try ok("bind schema", Binding.put(&db, arena, s.alpha, ctx, key, first.revision, schema_id, 2));
    const pinned_v2 = try up.commit(2, 202, payload);
    const absent = try up.commit(3, 203, null);
    const empty = try up.commit(4, 204, .{ .port = 5, .payload = "" });
    const fport0 = up.accept(s.rx.phy_payload, 5, 205, .{ .port = 0, .payload = "MAC command" });
    try check("FPort 0 cannot be presented as an application payload", support.isErr(fport0, error.InvalidFrame));
    // The radio runtime supplies no application payload for FPort 0.
    const mac_phy_payload = "\x40\x2a\x00\x00\x00\x00\x05\x00\x00\x01\x00\x00\x00\x00";
    const mac = (try ok("accept authenticated MAC-only frame", up.accept(mac_phy_payload, 5, 205, null))).uplink_id;

    const batch = [_]i64{ pinned_v2, absent, pinned_v1, pinned_v1, empty, unbound, mac };
    try check("batch returns only pinned refs and preserves historical versions", refsAre(Registry.refsForUplinks(&db, arena, s.alpha, &batch), &.{
        .{ .uplink_id = pinned_v1, .reference = v1 },
        .{ .uplink_id = pinned_v2, .reference = v2 },
    }));
    try check("other tenant cannot read pinned refs", refsAre(Registry.refsForUplinks(&db, arena, s.beta, &batch), &.{}));
    try check("empty batch", refsAre(Registry.refsForUplinks(&db, arena, s.alpha, &.{}), &.{}));
    const too_many: [101]i64 = @splat(pinned_v1);
    try check("batch bound", isSchemaErr(Registry.refsForUplinks(&db, arena, s.alpha, &too_many), .invalid_input));

    const pinned = struct {
        fn body(a: Allocator, ref: ?PayloadSchemaRef) ![]const u8 {
            const r = ref orelse return "1,NULL,NULL,NULL;";
            return std.fmt.allocPrint(a, "1,'{s}',{d},'{s}';", .{ r.schema_id, r.version, &r.content_hash });
        }
    };
    const expected_bodies = try std.mem.concat(arena, u8, &.{
        try pinned.body(arena, null),
        try pinned.body(arena, v1),
        try pinned.body(arena, v2),
        try pinned.body(arena, null),
    });
    try expectCells(arena, &db, "application event version 1 includes the committed schema identity only when pinned",
        \\SELECT json_extract(payload_json, '$.version'),
        \\                   json_extract(payload_json, '$.payload_schema.schema_id'),
        \\                   json_extract(payload_json, '$.payload_schema.version'),
        \\                   json_extract(payload_json, '$.payload_schema.content_hash')
        \\            FROM application_events WHERE tenant_id = ? ORDER BY sequence
    , &.{Db.text("alpha")}, expected_bodies);

    {
        var q = try db.query("EXPLAIN QUERY PLAN " ++ payload_refs.resolve_uplink_sql, &.{
            Db.text("alpha"), Db.int(pinned_v2), Db.text("00112233445566bb"), Db.int(5),
        });
        defer q.deinit();
        var found = false;
        while (try q.next()) {
            const detail = q.columnText(3);
            if (std.mem.startsWith(u8, detail, "SEARCH b USING INDEX sqlite_autoindex_payload_bindings_1 ") and
                std.mem.endsWith(u8, detail, "(tenant_id=? AND device_profile_id=? AND direction=? AND fport=?)"))
                found = true;
        }
        try check("binding resolution must use the full primary key", found);
    }

    const before = try support.snapshot(arena, &db, "uplink_payload_refs");
    const before_radio = try s.radioState(arena, &db);
    try db.exec(
        \\CREATE TEMP TRIGGER reject_pinned_event BEFORE INSERT ON application_events
        \\          WHEN EXISTS (SELECT 1 FROM uplink_payload_refs r
        \\            JOIN uplink_frames u ON u.tenant_id = r.tenant_id AND u.id = r.uplink_id
        \\            WHERE r.tenant_id = NEW.tenant_id AND u.correlation_id = NEW.correlation_id)
        \\          BEGIN SELECT RAISE(ABORT, 'reject after pinning'); END
    );
    const aborted = up.accept(s.rx.phy_payload, 6, 206, payload);
    try check("application event failure after pinning aborts acceptance", support.isErr(aborted, error.Unavailable));
    try check("accept rollback restores frames, events and refs", std.mem.eql(u8, try support.snapshot(arena, &db, "uplink_payload_refs"), before) and
        std.mem.eql(u8, try s.radioState(arena, &db), before_radio));

    const raw = try ok("raw enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, 1000, downlinkRequest(300)));
    const typed = try ok("typed enqueue", DownlinkTx.enqueueTyped(&db, arena, s.alpha, 1000, v1, downlinkRequest(301)));
    try check("raw downlink has no schema", schemaIs(DownlinkTx.payloadSchema(&db, arena, s.alpha, raw), null));
    try check("typed downlink exposes pinned schema", schemaIs(DownlinkTx.payloadSchema(&db, arena, s.alpha, typed), v1));
    const scoped = DownlinkTx.payloadSchema(&db, arena, s.beta, typed);
    try check("typed downlink read is tenant-scoped", support.isErr(scoped, error.NotFound));
    const foreign = DownlinkTx.enqueueTyped(&db, arena, s.alpha, 1000, beta_only, downlinkRequest(302));
    try check("typed enqueue rejects a foreign schema identity", support.isErr(foreign, error.NotFound));
    try support.expectConstraint(&db, "queue FK rejects a schema version in another tenant", "CONSTRAINT: FOREIGN KEY", try std.fmt.allocPrint(arena, "UPDATE downlink_queue SET schema_version = 3 WHERE tenant_id = " ++
        "'alpha' AND id = {d}", .{typed}));
    const wrong_hash = try PayloadSchemaRef.make(schema_id, 1, &v2.content_hash);
    const mismatch = DownlinkTx.enqueueTyped(&db, arena, s.alpha, 1000, wrong_hash, downlinkRequest(302));
    try check("typed enqueue rejects a hash mismatch", support.isErr(mismatch, error.NotFound));
    const typed_replay = DownlinkTx.enqueueTyped(&db, arena, s.alpha, 1000, v2, downlinkRequest(301));
    try check("typed replay preserves the original schema", try typed_replay == typed and
        schemaIs(DownlinkTx.payloadSchema(&db, arena, s.alpha, typed), v1));

    const schemas_before_retention = try support.snapshot(arena, &db, "payload_schemas");
    const Retention = struct {
        fn retainAfter(d: *Db, cutoff: i64) !void {
            const params = [_]Db.Data{ Db.text("alpha"), Db.int(cutoff) };
            try d.begin();
            errdefer d.rollback();
            try d.run("DELETE FROM uplink_receptions WHERE tenant_id = ? AND uplink_id " ++
                "< ?", &params);
            try d.run("DELETE FROM uplink_frames WHERE tenant_id = ? AND id < ?", &params);
            try d.commit();
        }
    };
    try Retention.retainAfter(&db, pinned_v2);
    try expectCells(arena, &db, "retention deletes the pruned frame", "SELECT id FROM uplink_frames WHERE tenant_id = ? AND id = ?", &.{ Db.text("alpha"), Db.int(pinned_v1) }, "");
    try check("retention removes only the pruned frame's pinned ref", refsAre(Registry.refsForUplinks(&db, arena, s.alpha, &.{ pinned_v1, pinned_v2 }), &.{
        .{ .uplink_id = pinned_v2, .reference = v2 },
    }));
    try Retention.retainAfter(&db, pinned_v2 + 1);
    try check("retention removes the last pinned uplink ref", refsAre(Registry.refsForUplinks(&db, arena, s.alpha, &.{ pinned_v1, pinned_v2 }), &.{}));
    try check("retention preserves all schema versions", std.mem.eql(u8, try support.snapshot(arena, &db, "payload_schemas"), schemas_before_retention));
    try support.expectConstraint(&db, "typed downlink prevents deletion of its schema", "CONSTRAINT: FOREIGN KEY", "DELETE FROM payload_schemas WHERE tenant_id = 'alpha' AND schema_id = " ++
        "'telemetry' AND version = 1");
    try check("retention preserves the typed downlink ref", schemaIs(DownlinkTx.payloadSchema(&db, arena, s.alpha, typed), v1));
}
