//! Payload schemas in RPC terms, shared by the services that decode or encode
//! application payloads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const wiretype = @import("../../../lib/wiretype.zig");
const Store = @import("../store.zig");
const ApiError = @import("api_error.zig").ApiError;
const Payloads = @import("payloads.zig").Payloads;
const Result = @import("compat").Result;

const Schemas = Store.Management.PayloadSchema;

/// A schema version, and the content hash it must have if the caller pinned it.
pub const Pin = struct {
    schema_id: []const u8,
    version: i64,
    content_hash: ?[]const u8 = null,

    pub fn matches(self: Pin, reference: domain.PayloadSchemaRef) bool {
        if (self.content_hash) |hash| if (!std.mem.eql(u8, hash, &reference.content_hash)) return false;
        return self.version == reference.version and std.mem.eql(u8, self.schema_id, reference.schema_id);
    }
};

/// The schema version named by two arguments, whose names start with `prefix`.
pub fn version(comptime prefix: []const u8, schema_id: []const u8, number: i32) Result(Pin, ApiError) {
    if (!domain.PayloadSchemaRef.validId(schema_id)) return .{ .err = ApiError.invalidArg(prefix ++ "schema_id", "malformed") };
    if (number < 1) return .{ .err = ApiError.invalidArg(prefix ++ "version", "out_of_range") };
    return .{ .ok = .{ .schema_id = schema_id, .version = number } };
}

pub fn pin(comptime prefix: []const u8, ref: Payloads.PayloadSchemaRef) Result(Pin, ApiError) {
    var out = version(prefix, ref.schema_id, ref.version);
    if (out == .err) return out;
    if (ref.content_hash) |hash| if (!domain.PayloadSchemaRef.validHash(hash)) return .{ .err = ApiError.invalidArg(prefix ++ "content_hash", "malformed") };
    out.ok.content_hash = ref.content_hash;
    return out;
}

pub fn toRef(arena: Allocator, reference: domain.PayloadSchemaRef) Allocator.Error!Payloads.PayloadSchemaRef {
    return .{ .schema_id = reference.schema_id, .version = @intCast(reference.version), .content_hash = try arena.dupe(u8, &reference.content_hash) };
}

/// `toRef` for the optional fields of a message, which are pointers.
pub fn createRef(arena: Allocator, reference: domain.PayloadSchemaRef) Allocator.Error!*const Payloads.PayloadSchemaRef {
    const out = try arena.create(Payloads.PayloadSchemaRef);
    out.* = try toRef(arena, reference);
    return out;
}

/// The values to encode, as the codec takes them.
pub fn inputs(arena: Allocator, values: []const Payloads.PayloadValueInput) Allocator.Error!Result([]const wiretype.Leaf.Input, ApiError) {
    if (values.len > wiretype.Schema.max_leaves) return .{ .err = ApiError.invalidArg("values", "out_of_range") };
    const out = try arena.alloc(wiretype.Leaf.Input, values.len);
    for (values, out) |value, *input| {
        const given = @as(u8, @intFromBool(value.integer_value != null)) + @intFromBool(value.boolean_value != null) + @intFromBool(value.bytes_value != null);
        if (given != 1) return .{ .err = ApiError.invalidArg(leafField(value.path), if (given == 0) "missing_value" else "unexpected_value") };
        input.* = .{ .path = value.path, .raw = if (value.integer_value) |n| .{ .int = n } else if (value.boolean_value) |b| .{ .bool = b } else .{ .bytes = value.bytes_value.? } };
    }
    return .{ .ok = out };
}

pub fn encode(arena: Allocator, schema: *const wiretype.Schema, values: []const wiretype.Leaf.Input) Allocator.Error!Result([]const u8, ApiError) {
    const value = switch (try wiretype.Leaf.toValue(arena, schema, values)) {
        .ok => |value| value,
        .err => |err| return .{ .err = ApiError.invalidArg(leafField(err.path), err.code()) },
    };
    return switch (try wiretype.Interp.encode(arena, schema, value)) {
        .ok => |payload| .{ .ok = payload },
        .err => |err| .{ .err = ApiError.invalidArg(leafField(err.path), err.code()) },
    };
}

/// The field to blame for a leaf; the root stands for the whole list.
fn leafField(path: []const u8) []const u8 {
    return if (path.len == 0) "values" else path;
}

pub fn decode(arena: Allocator, entry: *const Schemas.Entry, payload: []const u8) Allocator.Error!Payloads.PayloadDecode {
    const schema = try createRef(arena, entry.reference);
    const decoded = switch (try wiretype.Interp.decode(arena, &entry.schema, payload)) {
        .ok => |decoded| decoded,
        .err => |err| {
            const failure = try arena.create(Payloads.PayloadError);
            failure.* = .{
                .code = err.code(),
                .byte_offset = @intCast(err.location.byte_offset),
                .bit_offset = if (err.location.bit_offset) |bit| @intCast(bit) else null,
                .path = if (err.location.path.len == 0) null else err.location.path,
            };
            return .{ .status = .FAILED, .schema = schema, .@"error" = failure };
        },
    };
    const values = try arena.alloc(Payloads.DecodedValue, decoded.leaves.len);
    for (decoded.leaves, values) |leaf, *out| out.* = toValue(leaf);
    return .{ .status = .DECODED, .schema = schema, .values = values, .consumed_bytes = @intCast(decoded.consumed_bytes) };
}

fn toValue(leaf: wiretype.Leaf) Payloads.DecodedValue {
    var out: Payloads.DecodedValue = .{ .path = leaf.path, .kind = .INTEGER };
    switch (leaf.raw) {
        .int => |n| out.integer_value = n,
        .bool => |b| {
            out.kind = .BOOLEAN;
            out.boolean_value = b;
        },
        .bytes => |b| {
            out.kind = .BYTES;
            out.bytes_value = b;
        },
    }
    if (leaf.normalization) |n| {
        out.normalized_decimal = n.decimal;
        out.normalized_value = n.double;
        out.unit = n.unit;
        out.symbol = n.symbol;
    }
    return out;
}

/// Decodes the payloads of one reply, each with the schema version it was
/// linked to when it arrived. Loads a version once.
pub const Decoder = struct {
    db: *Store.T,
    arena: Allocator,
    tenant: domain.TenantId,
    loaded: std.ArrayList(Loaded) = .empty,
    /// About how many bytes the decoded values add to the reply.
    size: usize = 0,

    /// Decoded values can be far larger than their payload. A reply stops
    /// before they take more than this, so that it fits a 1 MiB frame.
    const max_size = 512 * 1024;

    const Loaded = struct { reference: domain.PayloadSchemaRef, entry: ?*const Schemas.Entry };
    pub const Error = error{StorageFailed} || Allocator.Error;

    /// Null if the reply has no room left for this payload. The first always
    /// has.
    pub fn decode(self: *Decoder, reference: ?domain.PayloadSchemaRef, payload: []const u8) Error!?*const Payloads.PayloadDecode {
        const out = try self.arena.create(Payloads.PayloadDecode);
        const entry = if (reference) |wanted| try self.load(wanted) else null;
        out.* = if (entry) |found| try payload_codec.decode(self.arena, found, payload) else .{ .status = .NO_SCHEMA };
        const added = sizeOf(out.*);
        if (self.size > 0 and self.size + added > max_size) return null;
        self.size += added;
        return out;
    }

    /// Null for a version that has since been deleted.
    fn load(self: *Decoder, wanted: domain.PayloadSchemaRef) Error!?*const Schemas.Entry {
        for (self.loaded.items) |loaded| if (loaded.reference.eql(wanted)) return loaded.entry;
        const entry: ?*const Schemas.Entry = switch (Schemas.find(self.db, self.arena, self.tenant, wanted.schema_id, wanted.version)) {
            .ok => |found| blk: {
                // Another definition may have taken the place of a deleted one.
                if (!found.reference.eql(wanted)) break :blk null;
                const kept = try self.arena.create(Schemas.Entry);
                kept.* = found;
                break :blk kept;
            },
            .err => |err| if (err == .not_found) null else return error.StorageFailed,
        };
        try self.loaded.append(self.arena, .{ .reference = wanted, .entry = entry });
        return entry;
    }

    fn sizeOf(decoded: Payloads.PayloadDecode) usize {
        // The identifiers of the schema, and the numbers and headers of a value.
        var bytes: usize = 256;
        for (decoded.values orelse &.{}) |value| {
            bytes += 64 + value.path.len;
            inline for (.{ value.bytes_value, value.normalized_decimal, value.unit, value.symbol }) |text| bytes += if (text) |t| t.len else 0;
        }
        return bytes;
    }
};

const payload_codec = @This();

const testing = std.testing;
const store_support = @import("../store/test/support.zig");

/// For tests: registers version 1 of "tank", a 16-bit level in units of 0.1 m.
pub fn fixture(db: *Store.T, arena: Allocator, tenant: domain.TenantId) !void {
    const text = "{\"format\":\"wiretype/1\",\"id\":\"tank\",\"version\":1,\"byte_order\":\"big\",\"max_length\":2," ++
        "\"fields\":[{\"name\":\"level\",\"type\":{\"kind\":\"uint\",\"bits\":16},\"scale\":\"0.1\",\"unit\":\"m\"}]}";
    const schema = (try wiretype.Schema.ofString(arena, text)).ok;
    const context: Store.Management.Context = .{ .key_id = store_support.resourceId("key"), .request_id = "fixture", .correlation_id = try .ofInt64(1), .now_ms = 1 };
    try testing.expect(try Schemas.register(db, arena, tenant, context, null, null, &schema) == .ok);
}

test "a reply stops before its decoded values grow too large" {
    var path: store_support.TempPath = .{};
    try path.init();
    defer path.deinit();
    var db = try store_support.openDb(path.path);
    defer db.close();
    const tenant = store_support.tenant("alpha");
    try db.exec("INSERT INTO tenants (tenant_id,name) VALUES ('alpha','Alpha');");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fixture(&db, arena, tenant);
    const reference = Schemas.find(&db, arena, tenant, "tank", 1).ok.reference;
    var decoder: Decoder = .{ .db = &db, .arena = arena, .tenant = tenant };
    try testing.expectEqual(.DECODED, (try decoder.decode(reference, "\x00\x01")).?.status);
    decoder.size = Decoder.max_size;
    try testing.expectEqual(null, try decoder.decode(reference, "\x00\x01"));
    // However large it is, the first one is part of the reply.
    decoder.size = 0;
    try testing.expect(try decoder.decode(null, "") != null);

    // Another definition under the same name decodes nothing.
    var other = reference;
    other.content_hash[10] = if (other.content_hash[10] == 'a') 'b' else 'a';
    try testing.expectEqual(.NO_SCHEMA, (try decoder.decode(other, "\x00\x01")).?.status);
}
