//! Port of test/lns_store/management_test.ml.

const std = @import("std");
const testing = std.testing;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const domain = @import("../../domain.zig");
const management = @import("../management.zig");
const support = @import("support.zig");
const Result = @import("../../../../lib/result.zig").Result;

const Error = management.Error;
const Tenant = management.Tenant;
const Applications = management.Applications;
const revision = support.revision;
const count = support.count;
const id = support.resourceId;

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

const context: management.Context = .{
    .key_id = id("operator-key"),
    .request_id = "request-001",
    .correlation_id = support.parse(domain.CorrelationId.ofInt64(1)),
    .now_ms = 1_700_000_000_321,
};

const alpha = support.tenant("alpha");
const beta = support.tenant("beta");
const third = support.tenant("third");
const revision_one = revision(1);
const fingerprint_a: [32]u8 = @splat('a');
const fingerprint_b: [32]u8 = @splat('b');
const idem: management.Idempotency = .{ .key = "create-1", .fingerprint = &fingerprint_a };
const gateway = support.eui("00112233445566aa");

const provision: Tenant.Bootstrap = .{
    .name = "Alpha",
    .gateway_eui = gateway,
    .gateway_name = "Alpha gateway",
    .net_id = "000000",
};

/// One test's database file and arena.
const Fixture = struct {
    tmp: support.TempPath = .{},
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture, label: []const u8) !void {
        self.arena_state = .init(testing.allocator);
        try self.tmp.init(label);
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
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        const provisioned = try ok("bootstrap", Tenant.bootstrap(&db, arena, alpha, context, idem, provision));
        const profile = try ok("profile", management.DeviceProfiles.get(&db, arena, alpha, provisioned.device_profile_id));
        try check("published Class A OTAA profile", std.mem.eql(u8, profile.device_class, "A") and
            std.mem.eql(u8, profile.activation_mode, "OTAA") and profile.published_at != null);
        const policy = try ok("policy", management.NetworkPolicies.get(&db, arena, alpha, provisioned.network_policy_id));
        try check("EU868 defaults", std.mem.eql(u8, policy.region, "EU868") and policy.rx2_frequency_hz == 869525000);
        try check("bootstrap audit count", 7 == try count(&db, "audit_events", alpha));
        var third_provision = provision;
        third_provision.name = "Third";
        try expectError("duplicate gateway rolls back bootstrap", "Already_exists", Tenant.bootstrap(&db, arena, third, context, idem, third_provision));
        for ([_][]const u8{ "tenants", "areas", "device_groups", "network_policies", "applications", "device_profiles", "gateways", "command_results", "audit_events" }) |table| {
            if (0 != try count(&db, table, third)) {
                std.debug.print("bootstrap rollback {s}\n", .{table});
                return error.TestUnexpectedResult;
            }
        }
        try expectError("policy with dependents", "Resource_in_use", management.NetworkPolicies.delete(&db, arena, alpha, context, provisioned.network_policy_id, revision_one));
        try check("failed delete emits no audit", 7 == try count(&db, "audit_events", alpha));
        _ = try ok("update bootstrapped tenant", Tenant.update(&db, arena, alpha, context, revision_one, .{ .name = "Changed", .enabled = false }));
    }
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        const replay = try ok("bootstrap replay after restart", Tenant.bootstrap(&db, arena, alpha, context, idem, provision));
        try check("bootstrap gateway replay", replay.gateway_eui.eql(gateway));
        const row = try ok("bootstrap snapshot", Tenant.createdRow(arena, replay.tenant));
        try check("bootstrap keeps original tenant", std.mem.eql(u8, row.name, "Alpha") and row.enabled and row.revision.eql(revision_one));
        try check("bootstrap replay emits no audit", 8 == try count(&db, "audit_events", alpha));
    }
}

test "lns_store management crud" {
    var f: Fixture = undefined;
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    const original = blk: {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        _ = try ok("tenant alpha", Tenant.create(&db, arena, alpha, context, null, .{ .name = "Alpha", .enabled = true }));
        _ = try ok("tenant beta", Tenant.create(&db, arena, beta, context, null, .{ .name = "Beta", .enabled = true }));
        const created = try ok("create application", Applications.create(&db, arena, alpha, context, idem, id("app"), application("App")));
        const initial = try ok("initial snapshot", Applications.createdRow(arena, created));
        const current = try ok("initial row", Applications.get(&db, arena, alpha, created.id));
        try check("snapshot includes database timestamps", std.mem.eql(u8, initial.created_at, current.created_at) and
            std.mem.eql(u8, initial.updated_at, current.updated_at));
        try expectError("cross-tenant get", "Not_found", Applications.get(&db, arena, beta, created.id));
        try expectError("cross-tenant update", "Not_found", Applications.update(&db, arena, beta, context, created.id, revision_one, application("Other")));
        const updated = try ok("CAS update", Applications.update(&db, arena, alpha, context, created.id, revision_one, application("Updated")));
        try check("revision increment", updated.toInt64() == 2);
        const replay = try ok("replay after update", Applications.create(&db, arena, alpha, context, idem, created.id, application("App")));
        const snapshot = try ok("snapshot after update", Applications.createdRow(arena, replay));
        try check("replay retains initial revision and name", snapshot.revision.eql(revision_one) and std.mem.eql(u8, snapshot.name, "App"));
        try expectError("stale update", "Conflict 2", Applications.update(&db, arena, alpha, context, created.id, revision_one, application("Stale")));
        try expectError("stale delete", "Conflict 2", Applications.delete(&db, arena, alpha, context, created.id, revision_one));
        const row = try ok("read updated", Applications.get(&db, arena, alpha, created.id));
        try check("stale update leaves row intact", std.mem.eql(u8, row.name, "Updated"));
        try check("failed CAS emits no audit", 3 == try count(&db, "audit_events", alpha));
        _ = try ok("delete application", Applications.delete(&db, arena, alpha, context, created.id, updated));
        break :blk created;
    };
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const replay = try ok("replay after delete and restart", Applications.create(&db, arena, alpha, context, idem, id("would-be-new"), application("App")));
    try check("same receipt", replay.id.eql(original.id) and replay.revision.eql(original.revision));
    const snapshot = try ok("snapshot after deletion", Applications.createdRow(arena, replay));
    try check("restart preserves original response", std.mem.eql(u8, snapshot.name, "App") and snapshot.revision.eql(revision_one));
    try check("replay leaves row deleted", 0 == try count(&db, "applications", alpha));
    const changed: management.Idempotency = .{ .key = idem.key, .fingerprint = &fingerprint_b };
    try expectError("changed request before expiry", "Idempotency_key_reused", Applications.create(&db, arena, alpha, context, changed, id("new-app"), application("New")));
    _ = try ok("other tenant can reuse key", Applications.create(&db, arena, beta, context, idem, id("beta-app"), application("App")));
    var later = context;
    later.now_ms += 86_400_000;
    const fresh = try ok("key expires at 24 hours", Applications.create(&db, arena, alpha, later, changed, id("new-app"), application("New")));
    try check("new receipt", fresh.id.eql(id("new-app")));
}

fn names(arena: std.mem.Allocator, page: anytype) ![]const []const u8 {
    const out = try arena.alloc([]const u8, page.items.len);
    for (out, page.items) |*n, row| n.* = row.name;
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
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("create tenant", Tenant.create(&db, arena, alpha, context, null, .{ .name = "Alpha", .enabled = true }));
    _ = try ok("create tenant", Tenant.create(&db, arena, beta, context, null, .{ .name = "Beta", .enabled = true }));
    for ([_][]const u8{ "b", "d", "f" }) |name|
        _ = try ok("application for pagination", Applications.create(&db, arena, alpha, context, null, id(name), application(name)));
    const first = try ok("first page", Applications.list(&db, arena, alpha, .{ .limit = 1 }));
    const cursor = first.next_cursor.?;
    try expectNames("first page contains b", try names(arena, first), &.{"b"});
    for ([_][]const u8{ "a", "e" }) |name|
        _ = try ok("application for pagination", Applications.create(&db, arena, alpha, context, null, id(name), application(name)));
    const next = try ok("continue after inserts", Applications.list(&db, arena, alpha, .{ .limit = 100, .cursor = cursor }));
    try expectNames("keyset remains stable across inserts", try names(arena, next), &.{ "d", "e", "f" });
    try check("keyset last page", next.next_cursor == null);
    try expectError("cross-tenant cursor", "Invalid_input", Applications.list(&db, arena, beta, .{ .cursor = cursor }));
    try expectError("cross-repository cursor", "Invalid_input", management.Areas.list(&db, arena, alpha, .{ .cursor = cursor }));
    try expectError("limit zero", "Invalid_input", Applications.list(&db, arena, alpha, .{ .limit = 0 }));
    try expectError("limit > 100", "Invalid_input", Applications.list(&db, arena, alpha, .{ .limit = 101 }));
}

test "lns_store management keys" {
    var f: Fixture = undefined;
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("tenant", Tenant.create(&db, arena, alpha, context, null, .{ .name = "Alpha", .enabled = true }));
    const secret_hash = "fake\x00hash";
    const key = try ok("key creation", management.ApiKeys.create(&db, arena, alpha, context, null, id("service-key"), .{
        .user_id = null,
        .name = "Service",
        .key_prefix = "service-prefix",
        .secret_hash = secret_hash,
        .scopes_json = "[\"devices:read\"]",
        .expires_at = null,
    }));
    const metadata = try ok("key metadata", management.ApiKeys.get(&db, arena, alpha, key.id));
    try check("key prefix", std.mem.eql(u8, metadata.key_prefix, "service-prefix"));
    const verifier = try ok("key lookup", management.ApiKeys.lookupKey(&db, arena, alpha, key.id));
    try check("binary hash round trip", std.mem.eql(u8, verifier.secret_hash, secret_hash));
    try expectError("cross-tenant verifier", "Not_found", management.ApiKeys.lookupKey(&db, arena, beta, key.id));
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
    const rev = try ok("revoke key", management.ApiKeys.revokeKey(&db, arena, alpha, context, key.id, key.revision));
    try check("revoke bumps revision", rev.toInt64() == 2);
    _ = try ok("repeat revoke", management.ApiKeys.revokeKey(&db, arena, alpha, context, key.id, key.revision));
    try check("one revoke audit", 3 == try count(&db, "audit_events", alpha));
}

test "lns_store management operator pages" {
    var f: Fixture = undefined;
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    for ([_]domain.TenantId{ third, beta, alpha }) |t|
        _ = try ok("create tenant", Tenant.create(&db, arena, t, context, null, .{ .name = t.toString(), .enabled = true }));
    const ids = struct {
        fn of(a: std.mem.Allocator, page: anytype) ![]const []const u8 {
            const out = try a.alloc([]const u8, page.items.len);
            for (out, page.items) |*n, row| n.* = try a.dupe(u8, row.tenant_id.toString());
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
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const boot = try ok("bootstrap for cleanup", Tenant.bootstrap(&db, arena, alpha, context, null, provision));
    try db.exec("INSERT INTO application_events (tenant_id, sequence, application_id, " ++
        "correlation_id, event_type, payload_json)\n" ++
        "           VALUES ('alpha', 1, 'alpha-app', 1, 'uplink', '{}')");
    try db.exec("INSERT INTO gateway_status (tenant_id, gateway_eui, gps_locked)\n" ++
        "           VALUES ('alpha', '00112233445566aa', 0)");
    const ops = struct {
        fn deleteApplication(d: *Db, a: std.mem.Allocator, app: domain.ResourceId) Result(void, Error) {
            return Applications.delete(d, a, alpha, context, app, revision_one);
        }
        fn deleteGateway(d: *Db, a: std.mem.Allocator) Result(void, Error) {
            return management.Gateways.delete(d, a, alpha, context, gateway, revision_one);
        }
    };
    try expectError("profile still blocks application deletion", "Resource_in_use", ops.deleteApplication(&db, arena, boot.application_id));
    try check("blocked delete rolls back event cleanup", 1 == try count(&db, "application_events", alpha));
    _ = try ok("remove profile", management.DeviceProfiles.delete(&db, arena, alpha, context, boot.device_profile_id, revision_one));
    try db.exec("CREATE TEMP TRIGGER reject_delete_audit BEFORE INSERT ON audit_events\n" ++
        "           WHEN NEW.action = 'delete' BEGIN SELECT RAISE(ABORT, 'test " ++
        "failure'); END");
    try expectError("gateway audit failure", "Unavailable", ops.deleteGateway(&db, arena));
    try expectError("application audit failure", "Unavailable", ops.deleteApplication(&db, arena, boot.application_id));
    for ([_][]const u8{ "gateways", "gateway_status", "applications", "application_events" }) |table| {
        if (1 != try count(&db, table, alpha)) {
            std.debug.print("audit failure rolls back {s}\n", .{table});
            return error.TestUnexpectedResult;
        }
    }
    try check("failed deletions add no audit", 8 == try count(&db, "audit_events", alpha));
    try db.exec("DROP TRIGGER reject_delete_audit");
    _ = try ok("delete gateway and status", ops.deleteGateway(&db, arena));
    _ = try ok("delete application and retained events", ops.deleteApplication(&db, arena, boot.application_id));
    for ([_][]const u8{ "gateways", "gateway_status", "applications", "application_events" }) |table| {
        if (0 != try count(&db, table, alpha)) {
            std.debug.print("successful delete removes {s}\n", .{table});
            return error.TestUnexpectedResult;
        }
    }
    try check("successful deletes audited", 10 == try count(&db, "audit_events", alpha));
}

test "lns_store management tenant dependents" {
    var f: Fixture = undefined;
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const kinds = struct {
        fn of(d: *Db, a: std.mem.Allocator, at: management.Context) ![]const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            for (try Tenant.dependents(d, a, alpha, at)) |dependent| try out.append(a, dependent.resource);
            return std.mem.join(a, " ", out.items);
        }
    };
    const boot = try ok("bootstrap", Tenant.bootstrap(&db, arena, alpha, context, idem, provision));
    try expectError("contents block deletion", "Resource_in_use", Tenant.delete(&db, arena, alpha, context, revision_one));
    try std.testing.expectEqualStrings("network_policy area gateway application device_group device_profile command_result", try kinds.of(&db, arena, context));

    _ = try ok("gateway", management.Gateways.delete(&db, arena, alpha, context, gateway, revision_one));
    _ = try ok("profile", management.DeviceProfiles.delete(&db, arena, alpha, context, boot.device_profile_id, revision_one));
    _ = try ok("group", management.DeviceGroups.delete(&db, arena, alpha, context, boot.device_group_id, revision_one));
    _ = try ok("application", Applications.delete(&db, arena, alpha, context, boot.application_id, revision_one));
    _ = try ok("area", management.Areas.delete(&db, arena, alpha, context, boot.area_id, revision_one));
    _ = try ok("policy", management.NetworkPolicies.delete(&db, arena, alpha, context, boot.network_policy_id, revision_one));
    try expectError("the replayable create blocks deletion", "Resource_in_use", Tenant.delete(&db, arena, alpha, context, revision_one));
    try std.testing.expectEqualStrings("command_result", try kinds.of(&db, arena, context));

    var later = context;
    later.now_ms += 86_400_000;
    try std.testing.expectEqualStrings("", try kinds.of(&db, arena, later));
    _ = try ok("deletion after the replay window", Tenant.delete(&db, arena, alpha, later, revision_one));
}

/// Tables whose rows exist only with a row of a reported kind.
const implied_dependents = [_][]const u8{ "gateway_status", "device_activations", "uplink_receptions", "uplink_payload_refs", "application_events", "downlink_attempts", "payload_bindings" };

test "lns_store management tenant dependents cover the schema" {
    var f: Fixture = undefined;
    try f.init("management");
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
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("legacy tenant", Tenant.create(&db, arena, alpha, context, null, .{ .name = "Alpha", .enabled = true }));
    _ = try ok("seed command result", Applications.create(&db, arena, alpha, context, idem, id("app"), application("App")));
    try db.exec(
        \\UPDATE command_results SET result_json = '["app","1"]'
        \\          WHERE tenant_id = 'alpha' AND message_type = 'applications.create'
    );
    const receipt = try ok("legacy replay retains id and revision", Applications.create(&db, arena, alpha, context, idem, id("app"), application("App")));
    try check("legacy receipt identity", receipt.id.eql(id("app")) and receipt.revision.eql(revision_one));
    try expectError("legacy response snapshot is unavailable", "Unavailable", Applications.createdRow(arena, receipt));
    try check("legacy replay writes no audit", 2 == try count(&db, "audit_events", alpha));
}

test "lns_store management snapshot redaction" {
    var f: Fixture = undefined;
    try f.init("management");
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    _ = try ok("tenant", Tenant.create(&db, arena, alpha, context, null, .{ .name = "Alpha", .enabled = true }));
    const user = try ok("create user", management.Users.create(&db, arena, alpha, context, idem, id("user"), .{
        .email = "user@example.test",
        .display_name = null,
        .password_hash = "test-verifier",
        .roles_json = "[]",
        .enabled = true,
    }));
    const snapshot = try ok("created user snapshot", management.Users.createdRow(arena, user));
    try check("snapshot omits password hash", std.mem.eql(u8, snapshot.password_hash, ""));
    const stored = try ok("read user", management.Users.get(&db, arena, alpha, user.id));
    try check("stored user keeps password hash", std.mem.eql(u8, stored.password_hash, "test-verifier"));
}
