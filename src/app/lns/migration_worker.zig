//! In-process, resumable-by-id import orchestration for staged legacy jobs.
//! The RPC client is event-loop owned; source records are loaded before the
//! first call and callbacks advance one idempotent write at a time.
const std = @import("std");
const context_mod = @import("../../lib/http/context.zig");
const rpc_client = @import("../lns_rpc_client.zig");
const rpc = @import("../lns/rpc.zig");
const dbstore = @import("dbstore");
const functions_service_mod = @import("../functions/service.zig");
const station_credentials_mod = @import("station_credentials.zig");
const station_listener_mod = @import("listeners/station_listener.zig");

const payload_stream_manifest = "{\"triggers\":[{\"type\":\"http\"}],\"grants\":{\"publish\":[\"stream:lns-payload\"]}}";
const dashboard_manifest = "{\"triggers\":[{\"type\":\"http\",\"event\":\"request\"}],\"grants\":{\"publish\":[\"stream:lns-payload\"]}}";
const payload_stream_source = @embedFile("../functions/templates/lns-payload-stream.js");
const dashboard_source = @embedFile("../functions/templates/lns-payload-dashboard.js");

const Gateway = struct {
    eui: []const u8,
    name: []const u8,
    description: ?[]const u8,
    tx_rf_chain: i32,
    antenna_gain_db: f64,
    latitude: ?f64,
    longitude: ?f64,
    altitude_m: ?f64,
    enabled: bool,
    basic_station: bool = false,
};
const Device = struct {
    dev_eui: []const u8,
    join_eui: []const u8,
    name: []const u8,
    description: ?[]const u8,
    enabled: bool,
    app_key: [16]u8,
};
const Tenant = struct {
    id: []const u8,
    name: []const u8,
    net_id: []const u8,
    gateways: []Gateway,
    devices: []Device,
};
const Plan = struct {
    arena: std.heap.ArenaAllocator,
    tenants: []Tenant,
    pub fn deinit(self: *Plan) void {
        for (self.tenants) |tenant| for (tenant.devices) |*device| std.crypto.secureZero(u8, &device.app_key);
        self.arena.deinit();
    }
};

pub fn start(ctx: *context_mod.Context) !void {
    const raw_id = (try ctx.paramAlloc("id")) orelse return error.BadRequest;
    defer ctx.allocator.free(raw_id);
    if (!validId(raw_id)) return error.BadRequest;
    const connection = ctx.services.lns_rpc orelse return unavailable(ctx);
    const api_key = ctx.services.lns_rpc_api_key orelse return unavailable(ctx);
    const paths = try jobPaths(ctx.allocator, ctx.services.control_db_path, raw_id);
    defer paths.deinit(ctx.allocator);
    if (!try isPending(ctx.allocator, paths.manifest)) return ctx.res.setJsonStatus(.conflict, .{ .@"error" = "migration_not_pending", .message = "the staged migration is already running or finished" });
    const station_credentials = try std.fs.path.join(ctx.allocator, &.{ paths.root, "station-credentials" });
    defer ctx.allocator.free(station_credentials);
    const station_client_map = try std.fs.path.join(ctx.allocator, &.{ paths.root, "station-client-map" });
    defer ctx.allocator.free(station_client_map);
    var plan = loadPlan(ctx.allocator, paths.lns, paths.join, station_credentials, station_client_map) catch return ctx.res.setJsonStatus(.unprocessable_entity, .{ .@"error" = "unsupported_migration", .message = "the source contains resources this importer cannot preserve" });
    const job = ctx.allocator.create(Job) catch |err| {
        plan.deinit();
        return err;
    };
    const owned_id = ctx.allocator.dupe(u8, raw_id) catch |err| {
        plan.deinit();
        return err;
    };
    const owned_manifest = ctx.allocator.dupe(u8, paths.manifest) catch |err| {
        ctx.allocator.free(owned_id);
        plan.deinit();
        return err;
    };
    job.* = .{ .allocator = ctx.allocator, .id = owned_id, .api_key = api_key, .connection = connection, .functions = ctx.services.functions, .plan = plan, .manifest = owned_manifest };
    ctx.res.setJsonStatus(.accepted, .{ .id = raw_id, .status = "running" }) catch |err| {
        job.deinit();
        return err;
    };
    writeStatus(job, "running");
    beginTenant(job) catch |err| {
        writeStatus(job, "failed");
        job.deinit();
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "migration_start_failed", .message = "could not start the LNS import" }),
        };
    };
}

const Paths = struct {
    root: []u8,
    lns: []u8,
    join: []u8,
    manifest: []u8,
    fn deinit(self: Paths, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        allocator.free(self.lns);
        allocator.free(self.join);
        allocator.free(self.manifest);
    }
};
fn jobPaths(allocator: std.mem.Allocator, db_path: []const u8, id: []const u8) !Paths {
    const parent = std.fs.path.dirname(db_path) orelse ".";
    const root = try std.fs.path.join(allocator, &.{ parent, "lns-migrations", id });
    errdefer allocator.free(root);
    const lns = try std.fs.path.join(allocator, &.{ root, "lns.sqlite3" });
    errdefer allocator.free(lns);
    const join = try std.fs.path.join(allocator, &.{ root, "join.sqlite3" });
    errdefer allocator.free(join);
    const manifest = try std.fs.path.join(allocator, &.{ root, "job.json" });
    return .{ .root = root, .lns = lns, .join = join, .manifest = manifest };
}

const Job = struct {
    allocator: std.mem.Allocator,
    id: []u8,
    api_key: []const u8,
    connection: *rpc_client.Connection,
    functions: ?*functions_service_mod.Service,
    plan: Plan,
    manifest: []u8,
    tenant_index: usize = 0,
    gateway_index: usize = 1,
    device_index: usize = 0,
    profile_id: ?[]u8 = null,
    fn deinit(self: *Job) void {
        if (self.profile_id) |value| self.allocator.free(value);
        self.plan.deinit();
        self.allocator.free(self.id);
        self.allocator.free(self.manifest);
        self.allocator.destroy(self);
    }
};

fn beginTenant(job: *Job) error{ OutOfMemory, Uv }!void {
    if (job.tenant_index >= job.plan.tenants.len) {
        writeStatus(job, "completed");
        job.deinit();
        return;
    }
    const tenant = job.plan.tenants[job.tenant_index];
    const first = tenant.gateways[0];
    const idem = try std.fmt.allocPrint(job.allocator, "migration:{s}:tenant:{d}", .{ job.id, job.tenant_index });
    defer job.allocator.free(idem);
    try job.connection.bootstrapTenant(job.allocator, job.api_key, idem, idem, .{ .id = tenant.id, .name = tenant.name, .gateway_eui = first.eui, .gateway_name = first.name, .net_id = tenant.net_id }, job, onBootstrap);
}

fn onBootstrap(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc_client.TenantBootstrapResult) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    const response = result catch |err| {
        std.log.err("LNS migration tenant bootstrap transport failed: {s}", .{@errorName(err)});
        return failJob(job);
    };
    switch (response) {
        .err => |err| switch (err) {
            .declared => |declared| switch (declared) {
                .invalid => |invalid| {
                    std.log.err("LNS migration tenant bootstrap rejected {s}: {s}", .{ invalid.field, invalid.reason });
                    return failJob(job);
                },
                else => {
                    std.log.err("LNS migration tenant bootstrap was rejected: {s}", .{@tagName(declared)});
                    return failJob(job);
                },
            },
            else => {
                std.log.err("LNS migration tenant bootstrap failed: {s}", .{@tagName(err)});
                return failJob(job);
            },
        },
        .ok => |created| {
            if (job.profile_id) |old| job.allocator.free(old);
            job.profile_id = job.allocator.dupe(u8, created.device_profile_id) catch return failJob(job);
            const first = tenantFor(job).gateways[0];
            if (first.basic_station) {
                job.connection.getGateway(job.allocator, job.api_key, tenantFor(job).id, first.eui, job.id, job, onBootstrapGateway) catch return failJob(job);
                return;
            }
            finishBootstrap(job);
        },
    }
}

fn onBootstrapGateway(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc_client.GatewayGetResult) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    const response = result catch return failJob(job);
    const current = switch (response) {
        .err => return failJob(job),
        .ok => |gateway| gateway,
    };
    if (current.transport == .BASIC_STATION) return finishBootstrap(job);
    const source = tenantFor(job).gateways[0];
    const update: rpc.Network.GatewayUpdate = .{
        .area_id = current.area_id,
        .name = source.name,
        .description = source.description,
        .transport = .BASIC_STATION,
        .tx_rf_chain = source.tx_rf_chain,
        .antenna_gain_db = source.antenna_gain_db,
        .latitude = source.latitude,
        .longitude = source.longitude,
        .altitude_m = source.altitude_m,
        .enabled = source.enabled,
    };
    const request_id = std.fmt.allocPrint(job.allocator, "migration:{s}:gateway-bootstrap:{d}", .{ job.id, job.tenant_index }) catch return failJob(job);
    defer job.allocator.free(request_id);
    job.connection.updateGateway(job.allocator, job.api_key, tenantFor(job).id, source.eui, current.revision, request_id, update, job, onBootstrapGatewayUpdated) catch return failJob(job);
}

fn onBootstrapGatewayUpdated(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc_client.GatewayUpdateResult) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    const response = result catch return failJob(job);
    if (response == .err) return failJob(job);
    finishBootstrap(job);
}

fn finishBootstrap(job: *Job) void {
    provisionFunctions(job, tenantFor(job)) catch return failJob(job);
    job.gateway_index = 1;
    job.device_index = 0;
    advance(job) catch failJob(job);
}

fn tenantFor(job: *Job) Tenant {
    return job.plan.tenants[job.tenant_index];
}

fn provisionFunctions(job: *Job, tenant: Tenant) !void {
    const service = job.functions orelse return error.FunctionsUnavailable;
    const versions = try service.list(job.allocator, tenant.id);
    var has_publisher = false;
    var has_dashboard = false;
    for (versions) |*version| {
        if (std.mem.eql(u8, version.name, "lns-payload-stream")) has_publisher = true;
        if (std.mem.eql(u8, version.name, "lns-payload-dashboard")) has_dashboard = true;
        version.deinit(job.allocator);
    }
    job.allocator.free(versions);
    if (!has_publisher) _ = try service.deploy(tenant.id, "lns-payload-stream", payload_stream_manifest, payload_stream_source);
    if (!has_dashboard) _ = try service.deploy(tenant.id, "lns-payload-dashboard", dashboard_manifest, dashboard_source);
}

fn advance(job: *Job) error{ OutOfMemory, Uv }!void {
    const tenant = job.plan.tenants[job.tenant_index];
    if (job.gateway_index < tenant.gateways.len) {
        const index = job.gateway_index;
        const gateway = tenant.gateways[index];
        const idem = try std.fmt.allocPrint(job.allocator, "migration:{s}:gateway:{d}:{d}", .{ job.id, job.tenant_index, index });
        defer job.allocator.free(idem);
        try job.connection.createGateway(job.allocator, job.api_key, tenant.id, idem, idem, .{
            .gateway_eui = gateway.eui,
            .name = gateway.name,
            .description = gateway.description,
            .transport = if (gateway.basic_station) .BASIC_STATION else .SEMTECH_UDP,
            .tx_rf_chain = gateway.tx_rf_chain,
            .antenna_gain_db = gateway.antenna_gain_db,
            .latitude = gateway.latitude,
            .longitude = gateway.longitude,
            .altitude_m = gateway.altitude_m,
            .enabled = gateway.enabled,
        }, job, onGateway);
        return;
    }
    if (job.device_index < tenant.devices.len) {
        const index = job.device_index;
        const device = tenant.devices[index];
        const idem = try std.fmt.allocPrint(job.allocator, "migration:{s}:device:{d}:{d}", .{ job.id, job.tenant_index, index });
        defer job.allocator.free(idem);
        try job.connection.createDevice(job.allocator, job.api_key, tenant.id, idem, idem, .{
            .dev_eui = device.dev_eui,
            .join_eui = device.join_eui,
            .device_profile_id = job.profile_id.?,
            .name = device.name,
            .description = device.description,
            .app_key = &device.app_key,
            .enabled = device.enabled,
        }, job, onDevice);
        return;
    }
    job.tenant_index += 1;
    job.gateway_index = 1;
    job.device_index = 0;
    try beginTenant(job);
}

fn onGateway(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc_client.GatewayCreateResult) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    const response = result catch return failJob(job);
    if (response == .err) return failJob(job);
    job.gateway_index += 1;
    advance(job) catch failJob(job);
}

fn onDevice(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc_client.DeviceCreateResult) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    const response = result catch return failJob(job);
    if (response == .err) return failJob(job);
    job.device_index += 1;
    advance(job) catch failJob(job);
}

fn failJob(job: *Job) void {
    writeStatus(job, "failed");
    job.deinit();
}

fn writeStatus(job: *Job, status: []const u8) void {
    var pid: ?[]u8 = null;
    if (std.mem.eql(u8, status, "running")) pid = std.fmt.allocPrint(job.allocator, ",\"pid\":{d}", .{std.c.getpid()}) catch return;
    defer if (pid) |value| job.allocator.free(value);
    const content = std.fmt.allocPrint(job.allocator, "{{\"id\":\"{s}\",\"status\":\"{s}\"{s}}}\n", .{ job.id, status, pid orelse "" }) catch return;
    defer job.allocator.free(content);
    const z = std.mem.concatWithSentinel(job.allocator, u8, &.{job.manifest}, 0) catch return;
    defer job.allocator.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    var offset: usize = 0;
    while (offset < content.len) {
        const count_written = std.c.write(fd, content[offset..].ptr, content.len - offset);
        if (count_written <= 0) return;
        offset += @intCast(count_written);
    }
}

fn loadPlan(allocator: std.mem.Allocator, lns_path: []const u8, join_path: []const u8, station_credentials_path: []const u8, station_client_map_path: []const u8) !Plan {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var station_credentials = try readStationCredentials(a, station_credentials_path);
    defer if (station_credentials) |*value| value.deinit(a);
    var station_client_map = try readStationClientMap(a, station_client_map_path);
    defer if (station_client_map) |*value| value.deinit(a);
    const lns_z = try std.mem.concatWithSentinel(a, u8, &.{lns_path}, 0);
    var db = try dbstore.Connection.open(lns_z);
    defer db.close() catch {};
    const attach = try db.prepare("ATTACH DATABASE ?1 AS migration_join;");
    defer attach.deinit();
    try attach.bindText(1, join_path);
    try attach.run();
    var tenants: std.ArrayList(Tenant) = .empty;
    errdefer tenants.deinit(a);
    var matched_station_credentials: usize = 0;
    var matched_station_client_map: usize = 0;
    const tenant_rows = try db.prepare("SELECT t.tenant_id,t.name,p.net_id,(SELECT COUNT(*) FROM network_policies x WHERE x.tenant_id=t.tenant_id),(SELECT COUNT(*) FROM areas x WHERE x.tenant_id=t.tenant_id),(SELECT COUNT(*) FROM applications x WHERE x.tenant_id=t.tenant_id),(SELECT COUNT(*) FROM device_groups x WHERE x.tenant_id=t.tenant_id),(SELECT COUNT(*) FROM device_profiles x WHERE x.tenant_id=t.tenant_id),t.enabled FROM tenants t JOIN network_policies p ON p.tenant_id=t.tenant_id ORDER BY t.tenant_id;");
    defer tenant_rows.deinit();
    while (try tenant_rows.next()) {
        if (tenant_rows.readInt64(3) != 1 or tenant_rows.readInt64(4) != 1 or tenant_rows.readInt64(5) != 1 or tenant_rows.readInt64(6) != 1 or tenant_rows.readInt64(7) != 1 or tenant_rows.readInt(8) == 0) return error.UnsupportedResources;
        const id = try dupeColumn(a, &tenant_rows, 0);
        const name = try dupeColumn(a, &tenant_rows, 1);
        const net_id = try dupeColumn(a, &tenant_rows, 2);
        if (!try defaultResources(&db, id, name, net_id)) return error.UnsupportedResources;
        var gateways: std.ArrayList(Gateway) = .empty;
        errdefer gateways.deinit(a);
        const gw_rows = try db.prepare("SELECT gateway_eui,name,description,tx_rf_chain,antenna_gain_db,latitude,longitude,altitude_m,enabled FROM gateways WHERE tenant_id=?1 ORDER BY gateway_eui;");
        defer gw_rows.deinit();
        try gw_rows.bindText(1, id);
        while (try gw_rows.next()) {
            const eui = try dupeColumn(a, &gw_rows, 0);
            const parsed_eui = @import("domain.zig").Eui64.ofString(eui) catch return error.InvalidDatabase;
            const bearer_station = if (station_credentials) |*credentials| credentials.entries.contains(parsed_eui.bits) else false;
            const certificate_station = if (station_client_map) |*credentials| certificateMapHasGateway(credentials, parsed_eui.bits) else false;
            const basic_station = bearer_station or certificate_station;
            if (bearer_station) matched_station_credentials += 1;
            if (certificate_station) matched_station_client_map += 1;
            try gateways.append(a, .{
                .eui = eui,
                .name = try dupeColumn(a, &gw_rows, 1),
                .description = try dupeOptional(a, &gw_rows, 2),
                .tx_rf_chain = gw_rows.readInt(3),
                .antenna_gain_db = gw_rows.readDouble(4),
                .latitude = optionalDouble(&gw_rows, 5),
                .longitude = optionalDouble(&gw_rows, 6),
                .altitude_m = optionalDouble(&gw_rows, 7),
                .enabled = gw_rows.readInt(8) != 0,
                .basic_station = basic_station,
            });
        }
        if (gateways.items.len == 0) return error.UnsupportedResources;
        const bootstrap_gateway = for (gateways.items, 0..) |gateway, index| {
            if (gateway.description == null and gateway.tx_rf_chain == 0 and gateway.antenna_gain_db == 0 and gateway.latitude == null and gateway.longitude == null and gateway.altitude_m == null and gateway.enabled) break index;
        } else return error.UnsupportedResources;
        std.mem.swap(Gateway, &gateways.items[0], &gateways.items[bootstrap_gateway]);
        var devices: std.ArrayList(Device) = .empty;
        errdefer {
            for (devices.items) |*device| std.crypto.secureZero(u8, &device.app_key);
            devices.deinit(a);
        }
        const dev_rows = try db.prepare("SELECT d.dev_eui,d.join_eui,d.name,d.description,d.enabled,c.app_key FROM devices d JOIN migration_join.join_credentials c ON c.tenant_id=d.tenant_id AND c.dev_eui=d.dev_eui AND c.join_eui=d.join_eui WHERE d.tenant_id=?1 ORDER BY d.dev_eui;");
        defer dev_rows.deinit();
        try dev_rows.bindText(1, id);
        while (try dev_rows.next()) {
            const blob = dev_rows.readBlob(5) orelse return error.CredentialMismatch;
            if (blob.len != 16) return error.CredentialMismatch;
            var app_key: [16]u8 = undefined;
            @memcpy(&app_key, blob);
            try devices.append(a, .{ .dev_eui = try dupeColumn(a, &dev_rows, 0), .join_eui = try dupeColumn(a, &dev_rows, 1), .name = try dupeColumn(a, &dev_rows, 2), .description = try dupeOptional(a, &dev_rows, 3), .enabled = dev_rows.readInt(4) != 0, .app_key = app_key });
        }
        try tenants.append(a, .{ .id = id, .name = name, .net_id = net_id, .gateways = try gateways.toOwnedSlice(a), .devices = try devices.toOwnedSlice(a) });
    }
    const unsupported_unconfigured = try db.prepare(
        "SELECT COUNT(*) FROM tenants t WHERE NOT EXISTS (SELECT 1 FROM network_policies p WHERE p.tenant_id=t.tenant_id) AND (" ++
            "EXISTS (SELECT 1 FROM gateways x WHERE x.tenant_id=t.tenant_id) OR " ++
            "EXISTS (SELECT 1 FROM areas x WHERE x.tenant_id=t.tenant_id) OR " ++
            "EXISTS (SELECT 1 FROM applications x WHERE x.tenant_id=t.tenant_id) OR " ++
            "EXISTS (SELECT 1 FROM device_groups x WHERE x.tenant_id=t.tenant_id) OR " ++
            "EXISTS (SELECT 1 FROM device_profiles x WHERE x.tenant_id=t.tenant_id) OR " ++
            "EXISTS (SELECT 1 FROM devices x WHERE x.tenant_id=t.tenant_id));",
    );
    defer unsupported_unconfigured.deinit();
    if (!(try unsupported_unconfigured.next()) or unsupported_unconfigured.readInt64(0) != 0) return error.UnsupportedResources;
    const importable_tenants = try db.prepare("SELECT COUNT(*) FROM tenants t WHERE EXISTS (SELECT 1 FROM network_policies p WHERE p.tenant_id=t.tenant_id);");
    defer importable_tenants.deinit();
    if (!(try importable_tenants.next()) or importable_tenants.readInt64(0) != tenants.items.len or tenants.items.len == 0) return error.UnsupportedResources;
    if (station_credentials) |credentials| if (matched_station_credentials != credentials.entries.count()) return error.UnsupportedResources;
    if (station_client_map) |credentials| if (matched_station_client_map != credentials.entries.count()) return error.UnsupportedResources;
    return .{ .arena = arena, .tenants = try tenants.toOwnedSlice(a) };
}

fn readStationCredentials(allocator: std.mem.Allocator, path: []const u8) !?station_credentials_mod.Credentials {
    const zpath = try std.mem.concatWithSentinel(allocator, u8, &.{path}, 0);
    defer allocator.free(zpath);
    const fd = std.c.open(zpath, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
    if (fd < 0) return error.InvalidCredentials;
    defer _ = std.c.close(fd);
    const bytes = try allocator.alloc(u8, station_credentials_mod.max_bytes + 1);
    defer allocator.free(bytes);
    defer std.crypto.secureZero(u8, bytes);
    var length: usize = 0;
    while (length < bytes.len) {
        const count = std.c.read(fd, bytes[length..].ptr, bytes.len - length);
        if (count < 0) return error.InvalidCredentials;
        if (count == 0) break;
        length += @intCast(count);
    }
    if (length == 0) return null;
    if (length > station_credentials_mod.max_bytes) return error.InvalidCredentials;
    return try station_credentials_mod.parse(allocator, bytes[0..length]);
}

fn readStationClientMap(allocator: std.mem.Allocator, path: []const u8) !?@import("station_server.zig").CertificateCredentials {
    const zpath = try std.mem.concatWithSentinel(allocator, u8, &.{path}, 0);
    defer allocator.free(zpath);
    const fd = std.c.open(zpath, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
    if (fd < 0) return error.InvalidCredentials;
    defer _ = std.c.close(fd);
    const bytes = try allocator.alloc(u8, 1_048_577);
    defer allocator.free(bytes);
    var length: usize = 0;
    while (length < bytes.len) {
        const count = std.c.read(fd, bytes[length..].ptr, bytes.len - length);
        if (count < 0) return error.InvalidCredentials;
        if (count == 0) break;
        length += @intCast(count);
    }
    if (length == 0) return null;
    if (length > 1_048_576) return error.InvalidCredentials;
    var diagnostic: ?station_listener_mod.Diagnostic = null;
    return try station_listener_mod.parseCertificateMap(allocator, bytes[0..length], &diagnostic);
}

fn certificateMapHasGateway(credentials: *@import("station_server.zig").CertificateCredentials, gateway: u64) bool {
    var iterator = credentials.entries.valueIterator();
    while (iterator.next()) |value| if (value.* == gateway) return true;
    return false;
}

fn dupeColumn(allocator: std.mem.Allocator, statement: *const dbstore.Statement, column: usize) ![]u8 {
    return allocator.dupe(u8, statement.readText(column) orelse return error.InvalidDatabase);
}
fn dupeOptional(allocator: std.mem.Allocator, statement: *const dbstore.Statement, column: usize) !?[]u8 {
    const value = statement.readText(column) orelse return null;
    return try allocator.dupe(u8, value);
}
fn optionalDouble(statement: *const dbstore.Statement, column: usize) ?f64 {
    return if (statement.columnType(column) == .null) null else statement.readDouble(column);
}

fn defaultResources(db: *dbstore.Connection, tenant_id: []const u8, name: []const u8, net_id: []const u8) !bool {
    const statement = try db.prepare(
        "SELECT " ++
            "(SELECT COUNT(*) FROM network_policies WHERE tenant_id=?1 AND name=?2 AND net_id=?3 AND region='EU868' AND rx1_delay=1 AND rx2_delay=2 AND rx2_frequency_hz=869525000 AND rx2_data_rate=0 AND enabled=1)=1 " ++
            "AND (SELECT COUNT(*) FROM areas WHERE tenant_id=?1 AND name=?2 AND description IS NULL AND enabled=1)=1 " ++
            "AND (SELECT COUNT(*) FROM applications WHERE tenant_id=?1 AND name=?2 AND description IS NULL AND enabled=1)=1 " ++
            "AND (SELECT COUNT(*) FROM device_groups WHERE tenant_id=?1 AND name=?2 AND description IS NULL AND enabled=1)=1 " ++
            "AND (SELECT COUNT(*) FROM device_profiles WHERE tenant_id=?1 AND name=?2 AND profile_revision=1 AND lorawan_version='1.0.4' AND region='EU868' AND device_class='A' AND activation_mode='OTAA' AND adr_enabled=1 AND max_data_rate IS NULL AND rx1_delay=1 AND published_at IS NOT NULL)=1;",
    );
    defer statement.deinit();
    try statement.bindText(1, tenant_id);
    try statement.bindText(2, name);
    try statement.bindText(3, net_id);
    if (!(try statement.next())) return error.InvalidDatabase;
    if (statement.readInt(0) != 1) return false;
    const integrations_table = try db.prepare("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='integrations';");
    defer integrations_table.deinit();
    if (!(try integrations_table.next())) return error.InvalidDatabase;
    if (integrations_table.readInt64(0) == 0) return true;
    const integrations = try db.prepare("SELECT COUNT(*) FROM integrations WHERE tenant_id=?1;");
    defer integrations.deinit();
    try integrations.bindText(1, tenant_id);
    if (!(try integrations.next())) return error.InvalidDatabase;
    return integrations.readInt64(0) == 0;
}

fn isPending(allocator: std.mem.Allocator, path: []const u8) !bool {
    const z = try std.mem.concatWithSentinel(allocator, u8, &.{path}, 0);
    defer allocator.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var buffer: [256]u8 = undefined;
    const n = std.c.read(fd, &buffer, buffer.len);
    if (n <= 0) return false;
    const ManifestState = struct { status: []const u8, pid: ?i32 = null };
    const parsed = std.json.parseFromSlice(ManifestState, allocator, buffer[0..@intCast(n)], .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    return if (std.mem.eql(u8, parsed.value.status, "pending") or std.mem.eql(u8, parsed.value.status, "failed")) true else if (std.mem.eql(u8, parsed.value.status, "running")) parsed.value.pid != std.c.getpid() else false;
}
fn validId(value: []const u8) bool {
    if (value.len != 32) return false;
    for (value) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}
fn unavailable(ctx: *context_mod.Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "lns_rpc_unavailable", .message = "LNS RPC is not configured" });
}
