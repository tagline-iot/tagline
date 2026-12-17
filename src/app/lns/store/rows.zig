//! Typed decoders for the configuration tables (OCaml
//! `lib/lns_store/rows.ml`). Each `ofRow` reads the projection in `columns`
//! order from a statement positioned on a row; `ofValues` reads the same
//! projection from values.
//!
//! Port shape: a table is a record type plus a comptime list of
//! `.{ column, decoder }` specs in projection order; `columns` is derived
//! from it, so the two cannot drift. Text and blob fields are copied into
//! the caller's allocator (an arena: records have no `deinit`), because a
//! statement's column bytes die at its next step. Errors identify the
//! column without its contents.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Result = @import("../../../lib/result.zig").Result;
const domain = @import("../domain.zig");
const TenantId = domain.TenantId;
const ResourceId = domain.ResourceId;
const Revision = domain.Revision;
const CorrelationId = domain.CorrelationId;
const Eui64 = domain.Eui64;

pub const Data = Db.Data;

/// OCaml `Invalid_column of string`: the static column name.
pub const Error = union(enum) {
    invalid_column: []const u8,
};

pub fn Decoded(comptime T: type) type {
    return Allocator.Error!Result(T, Error);
}

// ---------------------------------------------------------------------------
// Column decoders. Each is a type with `T` and
// `decode(gpa, Data) Allocator.Error!?T`; `null` means invalid.

const text = struct {
    pub const T = []const u8;
    pub fn decode(gpa: Allocator, d: Data) Allocator.Error!?T {
        return switch (d) {
            .text => |s| try gpa.dupe(u8, s),
            else => null,
        };
    }
};

const blob = struct {
    pub const T = []const u8;
    pub fn decode(gpa: Allocator, d: Data) Allocator.Error!?T {
        return switch (d) {
            .blob => |s| try gpa.dupe(u8, s),
            else => null,
        };
    }
};

const integer = struct {
    pub const T = i64;
    pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
        return switch (d) {
            .int => |n| n,
            else => null,
        };
    }
};

const real = struct {
    pub const T = f64;
    pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
        return switch (d) {
            .float => |f| f,
            else => null,
        };
    }
};

const boolean = struct {
    pub const T = bool;
    pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
        return switch (d) {
            .int => |n| switch (n) {
                0 => false,
                1 => true,
                else => null,
            },
            else => null,
        };
    }
};

/// NULL decodes to `null`; anything else through `D`.
fn optional(comptime D: type) type {
    return struct {
        pub const T = ?D.T;
        pub fn decode(gpa: Allocator, d: Data) Allocator.Error!?T {
            if (d == .null) return @as(T, null);
            const value = (try D.decode(gpa, d)) orelse return null;
            return @as(T, value);
        }
    };
}

/// Text accepted by `valid`, copied.
fn restrictText(comptime valid: fn ([]const u8) bool) type {
    return struct {
        pub const T = []const u8;
        pub fn decode(gpa: Allocator, d: Data) Allocator.Error!?T {
            return switch (d) {
                .text => |s| if (valid(s)) try gpa.dupe(u8, s) else null,
                else => null,
            };
        }
    };
}

fn intRange(comptime min: i64, comptime max: i64) type {
    return struct {
        pub const T = i64;
        pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
            return switch (d) {
                .int => |n| if (n >= min and n <= max) n else null,
                else => null,
            };
        }
    };
}

/// OCaml `Float.compare`: NaN is below every number, so it never passes.
fn realRange(comptime min: f64, comptime max: f64) type {
    return struct {
        pub const T = f64;
        pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
            return switch (d) {
                .float => |f| if (f >= min and f <= max) f else null,
                else => null,
            };
        }
    };
}

fn oneOf(comptime choices: []const []const u8) type {
    return restrictText(struct {
        fn valid(s: []const u8) bool {
            for (choices) |choice| if (std.mem.eql(u8, s, choice)) return true;
            return false;
        }
    }.valid);
}

/// Text parsed by a domain `ofString`.
fn slug(comptime S: type) type {
    return struct {
        pub const T = S;
        pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
            return switch (d) {
                .text => |s| S.ofString(s) catch null,
                else => null,
            };
        }
    };
}

/// An integer parsed by a domain `ofInt64`.
fn positive(comptime P: type) type {
    return struct {
        pub const T = P;
        pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
            return switch (d) {
                .int => |n| P.ofInt64(n) catch null,
                else => null,
            };
        }
    };
}

const tenant_id = slug(TenantId);
const resource_id = slug(ResourceId);
const revision = positive(Revision);
const correlation_id = positive(CorrelationId);

/// Lowercase EUI-64 hex only.
const eui = struct {
    pub const T = Eui64;
    pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
        return switch (d) {
            .text => |s| blk: {
                for (s) |c| if (std.ascii.isUpper(c)) break :blk null;
                break :blk Eui64.ofString(s) catch null;
            },
            else => null,
        };
    }
};

const nonempty = restrictText(struct {
    fn valid(s: []const u8) bool {
        return s.len > 0;
    }
}.valid);

const request_token = restrictText(struct {
    fn valid(s: []const u8) bool {
        if (s.len < 1 or s.len > 128) return false;
        for (s) |c| if (c < '!' or c > '~') return false;
        return true;
    }
}.valid);

const net_id = restrictText(struct {
    fn valid(s: []const u8) bool {
        if (s.len != 6) return false;
        for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
        return true;
    }
}.valid);

/// A text column naming one tag of `E` (by `E.wire`).
fn tag(comptime E: type) type {
    return struct {
        pub const T = E;
        pub fn decode(_: Allocator, d: Data) Allocator.Error!?T {
            const s = switch (d) {
                .text => |s| s,
                else => return null,
            };
            inline for (comptime std.enums.values(E)) |e| {
                if (std.mem.eql(u8, s, e.wire())) return e;
            }
            return null;
        }
    };
}

// ---------------------------------------------------------------------------
// The generic table decoder.

/// One projected column: its name, the record field and the decoder.
const Column = struct {
    name: []const u8,
    field: []const u8,
    decoder: type,
};

fn col(comptime name: []const u8, comptime decoder: type) Column {
    return .{ .name = name, .field = name, .decoder = decoder };
}

fn joinColumns(comptime spec: []const Column) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (spec, 0..) |c, i| out = out ++ (if (i == 0) "" else ", ") ++ c.name;
        return out;
    }
}

/// OCaml `read`: column `i` of `values`, missing or invalid → its name.
fn decode(comptime T: type, comptime spec: []const Column, gpa: Allocator, values: []const Data) Decoded(T) {
    var out: T = undefined;
    inline for (spec, 0..) |c, i| {
        const value = if (i < values.len) try c.decoder.decode(gpa, values[i]) else null;
        @field(out, c.field) = value orelse return .{ .err = .{ .invalid_column = c.name } };
    }
    return .{ .ok = out };
}

/// Up to `max` typed columns of the current row (OCaml `stmt_column`).
fn rowValues(comptime max: usize, rows: *const Db.Rows, buf: *[max]Data) []const Data {
    const n = @min(rows.dataCount(), max);
    for (buf[0..n], 0..) |*slot, i| slot.* = rows.columnData(i);
    return buf[0..n];
}

/// The decoder API of a table: `columns`, `ofRow`, `ofValues`.
fn Table(comptime T: type, comptime spec: []const Column) type {
    return struct {
        pub const columns = joinColumns(spec);

        pub fn ofValues(gpa: Allocator, values: []const Data) Decoded(T) {
            return decode(T, spec, gpa, values);
        }

        pub fn ofRow(gpa: Allocator, rows: *const Db.Rows) Decoded(T) {
            var buf: [spec.len]Data = undefined;
            return decode(T, spec, gpa, rowValues(spec.len, rows, &buf));
        }
    };
}

// ---------------------------------------------------------------------------
// Tables.

pub const Tenants = struct {
    tenant_id: TenantId,
    name: []const u8,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("tenant_id", tenant_id),
        col("name", text),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(Tenants, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const Users = struct {
    id: ResourceId,
    tenant_id: TenantId,
    email: []const u8,
    display_name: ?[]const u8,
    password_hash: []const u8,
    roles_json: []const u8,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("email", text),
        col("display_name", optional(text)),
        col("password_hash", text),
        col("roles_json", text),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(Users, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const ApiKeys = struct {
    id: ResourceId,
    tenant_id: TenantId,
    user_id: ?ResourceId,
    name: []const u8,
    key_prefix: []const u8,
    secret_hash: []const u8,
    scopes_json: []const u8,
    expires_at: ?[]const u8,
    last_used_at: ?[]const u8,
    revoked_at: ?[]const u8,
    created_at: []const u8,
    revision: Revision,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("user_id", optional(resource_id)),
        col("name", text),
        col("key_prefix", text),
        col("secret_hash", blob),
        col("scopes_json", text),
        col("expires_at", optional(text)),
        col("last_used_at", optional(text)),
        col("revoked_at", optional(text)),
        col("created_at", text),
        col("revision", revision),
    };
    const D = Table(ApiKeys, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;

    /// The key without its secret hash.
    pub const Metadata = struct {
        id: ResourceId,
        tenant_id: TenantId,
        user_id: ?ResourceId,
        name: []const u8,
        key_prefix: []const u8,
        scopes_json: []const u8,
        expires_at: ?[]const u8,
        last_used_at: ?[]const u8,
        revoked_at: ?[]const u8,
        created_at: []const u8,
        revision: Revision,

        pub const ofRow = metadataOfRow;
        pub const ofValues = metadataOfValues;
    };

    const metadata_spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("user_id", optional(resource_id)),
        col("name", text),
        col("key_prefix", text),
        col("scopes_json", text),
        col("expires_at", optional(text)),
        col("last_used_at", optional(text)),
        col("revoked_at", optional(text)),
        col("created_at", text),
        col("revision", revision),
    };
    const M = Table(Metadata, &metadata_spec);
    pub const metadata_columns = M.columns;
    pub const metadataOfRow = M.ofRow;
    pub const metadataOfValues = M.ofValues;
};

pub const NetworkPolicies = struct {
    id: ResourceId,
    tenant_id: TenantId,
    name: []const u8,
    net_id: []const u8,
    region: []const u8,
    rx1_delay: i64,
    rx2_delay: i64,
    rx2_frequency_hz: i64,
    rx2_data_rate: i64,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("name", text),
        col("net_id", net_id),
        col("region", oneOf(&.{"EU868"})),
        col("rx1_delay", intRange(1, 15)),
        col("rx2_delay", intRange(2, 16)),
        col("rx2_frequency_hz", integer),
        col("rx2_data_rate", intRange(0, 7)),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(NetworkPolicies, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const Areas = struct {
    id: ResourceId,
    tenant_id: TenantId,
    network_policy_id: ResourceId,
    name: []const u8,
    description: ?[]const u8,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("network_policy_id", resource_id),
        col("name", text),
        col("description", optional(text)),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(Areas, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const Gateways = struct {
    pub const Transport = enum {
        semtech_udp,
        basic_station,

        /// OCaml `transport_to_string`.
        pub fn wire(self: Transport) []const u8 {
            return @tagName(self);
        }
    };

    gateway_eui: Eui64,
    tenant_id: TenantId,
    area_id: ?ResourceId,
    name: []const u8,
    description: ?[]const u8,
    transport: Transport,
    tx_rf_chain: i64,
    antenna_gain_db: f64,
    latitude: ?f64,
    longitude: ?f64,
    altitude_m: ?f64,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,
    beacon_enabled: bool,
    class_b_downlink: bool,

    pub const transportToString = Transport.wire;

    const spec = [_]Column{
        col("gateway_eui", eui),
        col("tenant_id", tenant_id),
        col("area_id", optional(resource_id)),
        col("name", text),
        col("description", optional(text)),
        col("transport", tag(Transport)),
        col("tx_rf_chain", intRange(0, std.math.maxInt(i64))),
        col("antenna_gain_db", real),
        col("latitude", optional(realRange(-90, 90))),
        col("longitude", optional(realRange(-180, 180))),
        col("altitude_m", optional(real)),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
        col("beacon_enabled", boolean),
        col("class_b_downlink", boolean),
    };
    const D = Table(Gateways, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;

    /// A 15-value row from before Class B defaults both flags to false.
    pub fn ofValues(gpa: Allocator, values: []const Data) Decoded(Gateways) {
        if (values.len == 15) {
            var padded: [17]Data = undefined;
            @memcpy(padded[0..15], values);
            padded[15] = .{ .int = 0 };
            padded[16] = .{ .int = 0 };
            return D.ofValues(gpa, &padded);
        }
        return D.ofValues(gpa, values);
    }
};

pub const GatewayStatus = struct {
    gateway_eui: Eui64,
    tenant_id: TenantId,
    remote_endpoint: ?[]const u8,
    last_seen_at: ?[]const u8,
    last_pull_at: ?[]const u8,
    last_tx_ack_at: ?[]const u8,
    gps_locked: ?bool,
    packets_received: i64,
    packets_transmitted: i64,
    tx_failures: i64,
    health_json: []const u8,
    updated_at: []const u8,

    const counter = intRange(0, std.math.maxInt(i64));
    const spec = [_]Column{
        col("gateway_eui", eui),
        col("tenant_id", tenant_id),
        col("remote_endpoint", optional(text)),
        col("last_seen_at", optional(text)),
        col("last_pull_at", optional(text)),
        col("last_tx_ack_at", optional(text)),
        col("gps_locked", optional(boolean)),
        col("packets_received", counter),
        col("packets_transmitted", counter),
        col("tx_failures", counter),
        col("health_json", text),
        col("updated_at", text),
    };
    const D = Table(GatewayStatus, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
};

pub const Applications = struct {
    id: ResourceId,
    tenant_id: TenantId,
    name: []const u8,
    description: ?[]const u8,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("name", text),
        col("description", optional(text)),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(Applications, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const DeviceGroups = struct {
    id: ResourceId,
    tenant_id: TenantId,
    network_policy_id: ResourceId,
    name: []const u8,
    description: ?[]const u8,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("network_policy_id", resource_id),
        col("name", text),
        col("description", optional(text)),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(DeviceGroups, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const DeviceProfiles = struct {
    id: ResourceId,
    tenant_id: TenantId,
    group_id: ResourceId,
    application_id: ResourceId,
    name: []const u8,
    profile_revision: Revision,
    lorawan_version: []const u8,
    region: []const u8,
    device_class: []const u8,
    activation_mode: []const u8,
    adr_enabled: bool,
    max_data_rate: ?i64,
    rx1_delay: i64,
    published_at: ?[]const u8,
    created_at: []const u8,
    ping_slot_periodicity: ?i64,
    class_b_timeout_s: ?i64,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("group_id", resource_id),
        col("application_id", resource_id),
        col("name", text),
        col("profile_revision", revision),
        col("lorawan_version", oneOf(&.{"1.0.4"})),
        col("region", oneOf(&.{"EU868"})),
        col("device_class", oneOf(&.{ "A", "B", "C" })),
        col("activation_mode", oneOf(&.{"OTAA"})),
        col("adr_enabled", boolean),
        col("max_data_rate", optional(intRange(0, 7))),
        col("rx1_delay", intRange(1, 15)),
        col("published_at", optional(text)),
        col("created_at", text),
        col("ping_slot_periodicity", optional(intRange(0, 7))),
        col("class_b_timeout_s", optional(intRange(1, std.math.maxInt(i32)))),
    };
    const D = Table(DeviceProfiles, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;

    /// A 15-value row from before Class B has no ping-slot settings.
    pub fn ofValues(gpa: Allocator, values: []const Data) Decoded(DeviceProfiles) {
        if (values.len == 15) {
            var padded: [17]Data = undefined;
            @memcpy(padded[0..15], values);
            padded[15] = .null;
            padded[16] = .null;
            return D.ofValues(gpa, &padded);
        }
        return D.ofValues(gpa, values);
    }
};

pub const Devices = struct {
    dev_eui: Eui64,
    tenant_id: TenantId,
    join_eui: Eui64,
    device_profile_id: ResourceId,
    name: []const u8,
    description: ?[]const u8,
    join_credential_ref: []const u8,
    enabled: bool,
    revision: Revision,
    created_at: []const u8,
    updated_at: []const u8,

    const spec = [_]Column{
        col("dev_eui", eui),
        col("tenant_id", tenant_id),
        col("join_eui", eui),
        col("device_profile_id", resource_id),
        col("name", text),
        col("description", optional(text)),
        col("join_credential_ref", nonempty),
        col("enabled", boolean),
        col("revision", revision),
        col("created_at", text),
        col("updated_at", text),
    };
    const D = Table(Devices, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
    pub const ofValues = D.ofValues;
};

pub const AuditEvents = struct {
    pub const Outcome = enum {
        success,
        denied,
        invalid,
        conflict,
        failed,

        pub fn wire(self: Outcome) []const u8 {
            return @tagName(self);
        }
    };

    id: ResourceId,
    tenant_id: TenantId,
    actor_type: []const u8,
    actor_id: []const u8,
    action: []const u8,
    resource_type: []const u8,
    resource_id: []const u8,
    resource_revision: ?Revision,
    /// Management request ID.
    correlation_id: []const u8,
    result: Outcome,
    detail_json: []const u8,
    created_at: []const u8,

    const spec = [_]Column{
        col("id", resource_id),
        col("tenant_id", tenant_id),
        col("actor_type", text),
        col("actor_id", text),
        col("action", text),
        col("resource_type", text),
        col("resource_id", text),
        col("resource_revision", optional(revision)),
        col("correlation_id", request_token),
        col("result", tag(Outcome)),
        col("detail_json", text),
        col("created_at", text),
    };
    const D = Table(AuditEvents, &spec);
    pub const columns = D.columns;
    pub const ofRow = D.ofRow;
};

pub const CommandResults = struct {
    pub const Outcome = enum {
        accepted,
        rejected,

        pub fn wire(self: Outcome) []const u8 {
            return @tagName(self);
        }
    };

    tenant_id: TenantId,
    message_id: []const u8,
    correlation_id: CorrelationId,
    /// Method scope for idempotency keys.
    message_type: []const u8,
    outcome: Outcome,
    result_json: []const u8,
    committed_at: []const u8,
    idempotency_key: ?[]const u8,
    /// Binary digest of the request, present with the idempotency key.
    request_fingerprint: ?[]const u8,

    const spec = [_]Column{
        col("tenant_id", tenant_id),
        col("message_id", text),
        col("correlation_id", correlation_id),
        col("message_type", text),
        col("outcome", tag(Outcome)),
        col("result_json", text),
        col("committed_at", text),
        col("idempotency_key", optional(request_token)),
        col("request_fingerprint", optional(blob)),
    };
    const D = Table(CommandResults, &spec);
    pub const columns = D.columns;

    /// The idempotency key and the request fingerprint come together.
    pub fn ofRow(gpa: Allocator, rows: *const Db.Rows) Decoded(CommandResults) {
        const decoded = try D.ofRow(gpa, rows);
        const row = switch (decoded) {
            .ok => |r| r,
            .err => return decoded,
        };
        if ((row.idempotency_key != null) != (row.request_fingerprint != null))
            return .{ .err = .{ .invalid_column = "request_fingerprint" } };
        return decoded;
    }
};

test "lns_store rows: projections match the OCaml column lists" {
    try std.testing.expectEqualStrings("tenant_id, name, enabled, revision, created_at, updated_at", Tenants.columns);
    try std.testing.expectEqualStrings("id, tenant_id, email, display_name, password_hash, roles_json, enabled, revision, created_at, updated_at", Users.columns);
    try std.testing.expectEqualStrings("id, tenant_id, user_id, name, key_prefix, secret_hash, scopes_json, expires_at, last_used_at, revoked_at, created_at, revision", ApiKeys.columns);
    try std.testing.expectEqualStrings("id, tenant_id, user_id, name, key_prefix, scopes_json, expires_at, last_used_at, revoked_at, created_at, revision", ApiKeys.metadata_columns);
    try std.testing.expectEqualStrings("id, tenant_id, name, net_id, region, rx1_delay, rx2_delay, rx2_frequency_hz, rx2_data_rate, enabled, revision, created_at, updated_at", NetworkPolicies.columns);
    try std.testing.expectEqualStrings("id, tenant_id, network_policy_id, name, description, enabled, revision, created_at, updated_at", Areas.columns);
    try std.testing.expectEqualStrings("gateway_eui, tenant_id, area_id, name, description, transport, tx_rf_chain, antenna_gain_db, latitude, longitude, altitude_m, enabled, revision, created_at, updated_at, beacon_enabled, class_b_downlink", Gateways.columns);
    try std.testing.expectEqualStrings("gateway_eui, tenant_id, remote_endpoint, last_seen_at, last_pull_at, last_tx_ack_at, gps_locked, packets_received, packets_transmitted, tx_failures, health_json, updated_at", GatewayStatus.columns);
    try std.testing.expectEqualStrings("id, tenant_id, name, description, enabled, revision, created_at, updated_at", Applications.columns);
    try std.testing.expectEqualStrings("id, tenant_id, network_policy_id, name, description, enabled, revision, created_at, updated_at", DeviceGroups.columns);
    try std.testing.expectEqualStrings("id, tenant_id, group_id, application_id, name, profile_revision, lorawan_version, region, device_class, activation_mode, adr_enabled, max_data_rate, rx1_delay, published_at, created_at, ping_slot_periodicity, class_b_timeout_s", DeviceProfiles.columns);
    try std.testing.expectEqualStrings("dev_eui, tenant_id, join_eui, device_profile_id, name, description, join_credential_ref, enabled, revision, created_at, updated_at", Devices.columns);
    try std.testing.expectEqualStrings("id, tenant_id, actor_type, actor_id, action, resource_type, resource_id, resource_revision, correlation_id, result, detail_json, created_at", AuditEvents.columns);
    try std.testing.expectEqualStrings("tenant_id, message_id, correlation_id, message_type, outcome, result_json, committed_at, idempotency_key, request_fingerprint", CommandResults.columns);
}

test "lns_store rows: values decode, pad legacy rows and name the bad column" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ Tenants, Users, ApiKeys, NetworkPolicies, Areas, Gateways, GatewayStatus, Applications, DeviceGroups, DeviceProfiles, Devices, AuditEvents, CommandResults }) |T| {
        std.testing.refAllDecls(T);
    }
    std.testing.refAllDecls(ApiKeys);
    _ = &ApiKeys.metadataOfRow;

    const tenant = [_]Data{ .{ .text = "acme" }, .{ .text = "Acme" }, .{ .int = 1 }, .{ .int = 3 }, .{ .text = "c" }, .{ .text = "u" } };
    const decoded = (try Tenants.ofValues(arena, &tenant)).ok;
    try std.testing.expectEqualStrings("acme", decoded.tenant_id.toString());
    try std.testing.expect(decoded.enabled);
    try std.testing.expectEqual(@as(i64, 3), decoded.revision.toInt64());

    var bad = tenant;
    bad[2] = .{ .int = 2 };
    try std.testing.expectEqualStrings("enabled", (try Tenants.ofValues(arena, &bad)).err.invalid_column);
    try std.testing.expectEqualStrings("updated_at", (try Tenants.ofValues(arena, tenant[0..5])).err.invalid_column);

    const gateway = [_]Data{
        .{ .text = "0102030405060708" }, .{ .text = "acme" }, .null,             .{ .text = "gw" },  .null,
        .{ .text = "basic_station" },    .{ .int = 0 },       .{ .float = 2.5 }, .{ .float = 45.0 }, .null,
        .null,                           .{ .int = 1 },       .{ .int = 1 },     .{ .text = "c" },   .{ .text = "u" },
    };
    const gw = (try Gateways.ofValues(arena, &gateway)).ok;
    try std.testing.expectEqual(Gateways.Transport.basic_station, gw.transport);
    try std.testing.expect(!gw.beacon_enabled and !gw.class_b_downlink);
    try std.testing.expectEqual(@as(?f64, 45.0), gw.latitude);
    var upper = gateway;
    upper[0] = .{ .text = "01020304050607AB" };
    try std.testing.expectEqualStrings("gateway_eui", (try Gateways.ofValues(arena, &upper)).err.invalid_column);
    var nan = gateway;
    nan[8] = .{ .float = std.math.nan(f64) };
    try std.testing.expectEqualStrings("latitude", (try Gateways.ofValues(arena, &nan)).err.invalid_column);
}

// PORT STATUS
// source: lib/lns_store/rows.ml (+ .mli)
// todos: 0    confidence: medium
// note: per-table `decode` → comptime column specs (`columns` derived from
//       them); text/blob copied into the caller's allocator; `private`
//       records are plain structs; `Invalid_column` → `Error.invalid_column`
//       with the static name; `transport_to_string` → `Transport.wire`
