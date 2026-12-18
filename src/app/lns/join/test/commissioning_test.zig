//! Port of `test/lns_join/commissioning_test.ml`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const C = @import("../commissioning.zig");
const domain = @import("../../domain.zig");
const support = @import("support.zig");
const check = support.check;
const ok = support.ok;
const isErr = support.isErr;
const isCredential = support.isCredential;

const tenant_id = domain.TenantId.ofString("tenant-a") catch unreachable;
const other_tenant = domain.TenantId.ofString("tenant-b") catch unreachable;
const dev_eui = domain.Eui64.ofInt64(1);
const join_eui = domain.Eui64.ofInt64(2);
const app_key: [16]u8 = @splat(0x12);

const Ops = struct {
    arena: Allocator,
    db: *Db,

    fn prepare(self: Ops, request_id: []const u8) @import("../../../../lib/result.zig").Result(C.Credential, C.Error) {
        return C.prepareCredential(self.db, self.arena, request_id, tenant_id, dev_eui, join_eui, &app_key);
    }

    fn activate(self: Ops, request_id: []const u8, credential_ref: []const u8) @import("../../../../lib/result.zig").Result(C.Credential, C.Error) {
        return C.activateCredential(self.db, self.arena, request_id, tenant_id, dev_eui, credential_ref);
    }

    fn delete(self: Ops, request_id: []const u8, credential_ref: []const u8) @import("../../../../lib/result.zig").Result(void, C.Error) {
        return C.deleteCredential(self.db, self.arena, false, request_id, tenant_id, dev_eui, credential_ref);
    }

    fn requireActive(self: Ops, credential_ref: []const u8) @import("../../../../lib/result.zig").Result(void, C.Error) {
        return C.requireActive(self.db, self.arena, tenant_id, dev_eui, join_eui, credential_ref);
    }
};

test "lns_join commissioning: credential lifecycle" {
    var tmp: support.TempPath = .{};
    try tmp.init("commissioning");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var prepared: C.Credential = undefined;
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
        try check("changed key cannot reuse prepare ID", isErr(C.prepareCredential(&db, arena, "commission", tenant_id, dev_eui, join_eui, &changed_key), .{ .conflict = "request_id_reused" }));
        try check("foreign tenant sees reference as absent", isErr(C.activateCredential(&db, arena, "commission", other_tenant, dev_eui, credential_ref), .not_found));
        try check("same tenant wrong device conflicts", isErr(C.activateCredential(&db, arena, "commission", tenant_id, join_eui, credential_ref), .{ .conflict = "credential_mismatch" }));
    }
    const credential_ref = prepared.credential_ref;
    var active: C.Credential = undefined;
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const o: Ops = .{ .arena = arena, .db = &db };
        try check("prepare retry across reopen", isCredential(o.prepare("commission"), prepared));
        active = try ok("activate", o.activate("commission", credential_ref));
        try check("active state", active.state == .active);
        try check("active credential passes admission", o.requireActive(credential_ref) == .ok);
        try check("wrong JoinEUI fails admission", isErr(C.requireActive(&db, arena, tenant_id, dev_eui, dev_eui, credential_ref), .credential_not_active));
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
    const tenant = Db.text("tenant-a");
    const device = Db.text("0000000000000001");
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
        const Handoff = struct { Db.Data, []const u8, []const u8 };
        for ([_]Handoff{
            .{ tenant, "b", "planned" },
            .{ tenant, "a", "submitted" },
            .{ Db.text("tenant-b"), "foreign", "planned" },
        }) |h| try db.run(
            \\
            \\INSERT INTO join_accept_handoffs
            \\  (tenant_id, id, dev_eui, activation_id, gateway_eui, correlation_id, phy_payload, concentrator_tmst, frequency_hz, data_rate, power_dbm, deadline_monotonic_ms, status, created_at)
            \\VALUES (?, ?, ?, 'activation', '0000000000000003', ?, X'20', 0, 868100000, 'SF7BW125', 16, 1, ?, 1)
            \\
        , &.{ h[0], Db.text(h[1]), device, Db.text(h[1]), Db.text(h[2]) });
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
        try check("terminal handoffs still block device deletion", isErr(C.deleteCredential(&db, arena, true, "device-delete", tenant_id, dev_eui, credential_ref), .{ .resource_in_use = &ids }));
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
        try check("retained nonces block device deletion after handoff retention", isErr(C.deleteCredential(&db, arena, true, "device-delete", tenant_id, dev_eui, credential_ref), .consumed_dev_nonces));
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
