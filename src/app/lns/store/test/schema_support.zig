//! Shared fixture of the LNS store schema tests: a populated database, the
//! identifiers it uses, and helpers that open, load and compare sessions.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const gateway_core = @import("lorawan").gateway_core;
const store = @import("../../store.zig");
const schema = @import("../schema.zig");
const domain = @import("../../domain.zig");
const support = @import("support.zig");
const check = support.check;
const ok = support.ok;
const UplinkTx = store.UplinkTx;

pub const fixture =
    \\INSERT INTO tenants (tenant_id,name) VALUES ('alpha','Alpha'), ('beta','Beta');
    \\INSERT INTO users (id,tenant_id,email,password_hash)
    \\  VALUES ('user','alpha','example@example.test','test-hash');
    \\INSERT INTO api_keys (id,tenant_id,user_id,name,key_prefix,secret_hash)
    \\  VALUES ('key','alpha','user','Key','prefix',x'00');
    \\INSERT INTO network_policies (id,tenant_id,name,net_id) VALUES ('eu','alpha','EU','000000');
    \\INSERT INTO areas (id,tenant_id,network_policy_id,name) VALUES ('area','alpha','eu','Area');
    \\INSERT INTO gateways (gateway_eui,tenant_id,area_id,name)
    \\  VALUES ('00112233445566aa','alpha','area','Gateway');
    \\INSERT INTO gateway_status (gateway_eui,tenant_id,gps_locked) VALUES ('00112233445566aa','alpha',0);
    \\INSERT INTO applications (id,tenant_id,name) VALUES ('app','alpha','App');
    \\INSERT INTO device_groups (id,tenant_id,network_policy_id,name) VALUES ('group','alpha','eu','Group');
    \\INSERT INTO device_profiles (id,tenant_id,group_id,application_id,name)
    \\  VALUES ('profile','alpha','group','app','Profile');
    \\INSERT INTO devices (dev_eui,tenant_id,join_eui,device_profile_id,name,join_credential_ref)
    \\  VALUES ('00112233445566bb','alpha','fedcba9876543210','profile','Device','join-reference');
    \\INSERT INTO audit_events (id,tenant_id,actor_type,actor_id,action,resource_type,
    \\    resource_id,resource_revision,correlation_id,result)
    \\  VALUES ('audit','alpha','key','key','create','device','00112233445566bb',1,'req-42','success');
    \\INSERT INTO command_results (tenant_id,message_id,correlation_id,message_type,
    \\    outcome,result_json,idempotency_key,request_fingerprint)
    \\  VALUES ('alpha','message',42,'create-device','accepted','{}','retry-key',x'00'),
    \\    ('beta','message',42,'create-device','accepted','{}','retry-key',x'00'),
    \\    ('beta','other-method',43,'create-area','accepted','{}','retry-key',x'00');
;
pub const alpha = support.tenant("alpha");
pub const beta = support.tenant("beta");
pub const activation = support.parse(domain.ActivationId.ofInt64(1));
pub const gateway = support.eui("00112233445566aa");
pub const dev_eui = support.eui("00112233445566bb");
pub const dev_addr = domain.DevAddr.ofInt32(42);
pub const revision = support.revision;
/// Open with the first `count` migrations (OCaml `Migration_fixture`).
pub fn openAt(path: []const u8, count: usize) !Db {
    return switch (Db.open(testing.allocator, path, schema.migrations[0..count])) {
        .ok => |db| db,
        .err => error.OpenFailed,
    };
}
pub fn expectVersion(db: *Db) !void {
    try check("schema version 15", try support.scalar(db, "PRAGMA user_version", &.{}) == 15);
}
pub fn insertSessionKeys(db: *Db) !void {
    try db.exec(
        \\INSERT INTO device_sessions (tenant_id,activation_id,dev_eui,dev_addr,
        \\    network_session_key,application_session_key)
        \\  VALUES ('alpha',1,'00112233445566bb',42,zeroblob(16),zeroblob(16));
        \\INSERT INTO device_activations (tenant_id,activation_id,dev_eui,dev_addr)
        \\  VALUES ('alpha',1,'00112233445566bb',42);
    );
}
pub fn fingerprint(arena: Allocator, counter: i64) ![]const u8 {
    const bytes = try arena.alloc(u8, 32);
    @memset(bytes, @intCast(counter));
    return bytes;
}
pub fn frame(arena: Allocator, counter: i64, correlation: i64) !UplinkTx.Frame {
    return .{
        .correlation_id = support.parse(domain.CorrelationId.ofInt64(correlation)),
        .fcnt_up = counter,
        .fingerprint = try fingerprint(arena, counter),
        .phy_payload = "test radio frame",
        .application_payload = .{ .port = 5, .payload = "payload" },
        .acknowledgment = .{ .confirmed = .{ .expires_at_ms = 1000 } },
        .received_at = "2026-01-01T00:00:00Z",
    };
}
pub const rx: gateway_core.Uplink = .{
    .gateway = @bitCast(gateway.toInt64()),
    .phy_payload = "test radio frame",
    .frequency_hz = 868100000,
    .data_rate = .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125000 } },
    .rssi_dbm = -100.5,
    .snr_db = 5.0,
    .counter = .{ .tmst = .{ .counter_us = 42, .rx_rf_chain = 0 } },
    .gps_time_us = null,
};
pub fn radioState(arena: Allocator, db: *Db) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{
        "device_activations",
        "uplink_frames",
        "uplink_receptions",
        "application_events",
        "application_event_sequences",
    }) |table| {
        try out.appendSlice(arena, try support.snapshot(arena, db, table));
        try out.append(arena, '|');
    }
    return out.items;
}
pub fn load(arena: Allocator, db: *Db) !store.Session {
    return ok("reload session", store.loadSession(db, arena, alpha, activation));
}
pub fn sessionEql(a: store.Session, b: store.Session) bool {
    const counters_equal = switch (a.uplink_counter) {
        .uninitialized => b.uplink_counter == .uninitialized,
        .accepted => |x| switch (b.uplink_counter) {
            .uninitialized => false,
            .accepted => |y| x.fcnt == y.fcnt and std.mem.eql(u8, x.fingerprint, y.fingerprint),
        },
    };
    const ca = a.candidate;
    const cb = b.candidate;
    return counters_equal and a.version.eql(b.version) and a.n_fcnt_down == b.n_fcnt_down and
        a.a_fcnt_down == b.a_fcnt_down and ca.tenant_id.eql(cb.tenant_id) and
        ca.activation_id.eql(cb.activation_id) and ca.dev_eui.eql(cb.dev_eui) and
        ca.dev_addr.eql(cb.dev_addr);
}
