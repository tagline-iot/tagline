//! Payload schema registry, bindings and dry-run codecs, implemented from
//! payloads.thrift.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const wiretype = @import("../../../lib/wiretype.zig");
const Store = @import("../store.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const call_support = @import("call_support.zig");
const Common = @import("common.zig").Common;
const Payloads = @import("payloads.zig").Payloads;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const Scope = @import("scope.zig").Scope;
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCall = @import("store_call.zig").StoreCall;
const Timestamp = @import("timestamp.zig");
const Validate = @import("validate.zig");
const Result = @import("compat").Result;
const Thrift = @import("thrift").wire;

const Schemas = Store.Management.PayloadSchema;
const Bindings = Store.Management.PayloadBinding;

/// The largest descriptor that is parsed. The codec puts the same bound on
/// the canonical form.
const max_descriptor_bytes = 64 * 1024;

/// A schema version, and the content hash it must have if the caller pinned it.
const Pin = struct { schema_id: []const u8, version: i64, content_hash: ?[]const u8 = null };

const Method = enum { register, get, list, put_binding, list_bindings, delete_binding, decode, encode };
const rpc_names = .{
    .register = "registerSchema",
    .get = "getSchema",
    .list = "listSchemas",
    .put_binding = "putBinding",
    .list_bindings = "listBindings",
    .delete_binding = "deleteBinding",
    .decode = "decodePayload",
    .encode = "encodePayload",
};
const Response = union(enum) {
    schema: Payloads.PayloadSchema,
    schemas: Payloads.PayloadSchemaPage,
    binding: Payloads.PayloadBinding,
    bindings: Payloads.PayloadBindingPage,
    deleted,
    decoded: Payloads.PayloadDecode,
    encoded: []const u8,
};
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    conflict: Common.Conflict,
    in_use: Common.ResourceInUse,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
};

pub const Handler = struct {
    service: *Service,

    const Rpc = Payloads.PayloadSchemaService;

    pub fn registerSchema(self: *Handler, reply: anytype, args: Rpc.registerSchema_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .register, args) orelse return;
        state.begin(.schemas_write, .{ .register = own.descriptor });
    }

    pub fn getSchema(self: *Handler, reply: anytype, args: Rpc.getSchema_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .get, args) orelse return;
        state.begin(.schemas_read, .{ .get = own });
    }

    pub fn listSchemas(self: *Handler, reply: anytype, args: Rpc.listSchemas_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .list, args) orelse return;
        state.begin(.schemas_read, .{ .list = own.page });
    }

    pub fn putBinding(self: *Handler, reply: anytype, args: Rpc.putBinding_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .put_binding, args) orelse return;
        state.begin(.schemas_write, .{ .put_binding = own.binding });
    }

    pub fn listBindings(self: *Handler, reply: anytype, args: Rpc.listBindings_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .list_bindings, args) orelse return;
        state.begin(.schemas_write, .{ .list_bindings = own });
    }

    pub fn deleteBinding(self: *Handler, reply: anytype, args: Rpc.deleteBinding_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .delete_binding, args) orelse return;
        state.begin(.schemas_write, .{ .delete_binding = own });
    }

    pub fn decodePayload(self: *Handler, reply: anytype, args: Rpc.decodePayload_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .decode, args) orelse return;
        state.begin(.schemas_read, .{ .decode = own });
    }

    pub fn encodePayload(self: *Handler, reply: anytype, args: Rpc.encodePayload_args) void {
        const state, const own = call_support.accept(CallState, self.service, reply, .encode, args) orelse return;
        state.begin(.schemas_read, .{ .encode = own });
    }
};

/// The arguments as they arrived.
const Arguments = union(Method) {
    register: ?[]const u8,
    get: Handler.Rpc.getSchema_args,
    list: ?*const Common.PageRequest,
    put_binding: ?*const Payloads.PayloadBindingWrite,
    list_bindings: Handler.Rpc.listBindings_args,
    delete_binding: Handler.Rpc.deleteBinding_args,
    decode: Handler.Rpc.decodePayload_args,
    encode: Handler.Rpc.encodePayload_args,
};

/// What the storage job does, from valid arguments.
const Job = union(Method) {
    /// Parsed in the job: a descriptor takes too long to check on the loop.
    register: []const u8,
    get: Pin,
    list: Validate.Page,
    put_binding: struct { key: domain.PayloadBinding, schema: Pin, expected_revision: ?domain.Revision },
    list_bindings: struct { device_profile_id: domain.ResourceId, page: Validate.Page },
    delete_binding: struct { key: domain.PayloadBinding, expected_revision: domain.Revision },
    decode: struct { schema: Pin, payload: []const u8 },
    encode: struct { schema: Pin, values: []const wiretype.Leaf.Input },

    fn mode(self: Job) StoreCall.Mode {
        return switch (self) {
            .register, .put_binding, .delete_binding => .write,
            else => .read,
        };
    }
};

/// Checks arguments and runs jobs. A function that returns `error.Rejected`
/// has set `failure`.
const Work = struct {
    arena: Allocator,
    failure: ApiError = .internal,

    const Error = error{Rejected} || Allocator.Error;

    fn reject(self: *Work, failure: ApiError) error{Rejected} {
        self.failure = failure;
        return error.Rejected;
    }

    fn invalid(self: *Work, field: []const u8, reason: []const u8) error{Rejected} {
        return self.reject(ApiError.invalidArg(field, reason));
    }

    fn unwrap(self: *Work, result: anytype) error{Rejected}!@TypeOf(result.ok) {
        return switch (result) {
            .ok => |value| value,
            .err => |err| self.reject(err),
        };
    }

    // ---------------------------------------------------- arguments

    fn parse(self: *Work, arguments: Arguments) Error!Job {
        switch (arguments) {
            .register => |descriptor| {
                const text = descriptor orelse return self.invalid("descriptor", "missing");
                if (text.len > max_descriptor_bytes) return self.invalid("", "limit_exceeded");
                return .{ .register = text };
            },
            .get => |args| return .{ .get = try self.version("", args.schema_id orelse return self.invalid("schema_id", "missing"), args.version orelse return self.invalid("version", "missing")) },
            .list => |page| return .{ .list = try self.unwrap(Validate.page(page)) },
            .put_binding => |binding| {
                const value = binding orelse return self.invalid("binding", "missing");
                return .{ .put_binding = .{
                    .key = try self.bindingKey("binding.key.", value.key),
                    .schema = try self.pin("binding.schema.", value.schema),
                    .expected_revision = if (value.expected_revision) |n| try self.unwrap(Validate.revision("binding.expected_revision", n)) else null,
                } };
            },
            .list_bindings => |args| return .{ .list_bindings = .{
                .device_profile_id = try self.unwrap(Validate.resourceId("device_profile_id", args.device_profile_id orelse return self.invalid("device_profile_id", "missing"))),
                .page = try self.unwrap(Validate.page(args.page)),
            } },
            .delete_binding => |args| return .{ .delete_binding = .{
                .key = try self.bindingKey("key.", (args.key orelse return self.invalid("key", "missing")).*),
                .expected_revision = try self.unwrap(Validate.revision("expected_revision", args.expected_revision orelse return self.invalid("expected_revision", "missing"))),
            } },
            .decode => |args| return .{ .decode = .{
                .schema = try self.pin("schema.", (args.schema orelse return self.invalid("schema", "missing")).*),
                .payload = args.payload orelse return self.invalid("payload", "missing"),
            } },
            .encode => |args| return .{ .encode = .{
                .schema = try self.pin("schema.", (args.schema orelse return self.invalid("schema", "missing")).*),
                .values = try self.inputs(args.values orelse return self.invalid("values", "missing")),
            } },
        }
    }

    fn version(self: *Work, comptime prefix: []const u8, schema_id: []const u8, number: i32) Error!Pin {
        if (!domain.PayloadSchemaRef.validId(schema_id)) return self.invalid(prefix ++ "schema_id", "malformed");
        if (number < 1) return self.invalid(prefix ++ "version", "out_of_range");
        return .{ .schema_id = schema_id, .version = number };
    }

    fn pin(self: *Work, comptime prefix: []const u8, ref: Payloads.PayloadSchemaRef) Error!Pin {
        var out = try self.version(prefix, ref.schema_id, ref.version);
        if (ref.content_hash) |hash| if (!domain.PayloadSchemaRef.validHash(hash)) return self.invalid(prefix ++ "content_hash", "malformed");
        out.content_hash = ref.content_hash;
        return out;
    }

    fn bindingKey(self: *Work, comptime prefix: []const u8, key: Payloads.PayloadBindingKey) Error!domain.PayloadBinding {
        const profile = try self.unwrap(Validate.resourceId(prefix ++ "device_profile_id", key.device_profile_id));
        const direction: domain.PayloadBinding.Direction = switch (key.direction) {
            .UPLINK => .uplink,
            .DOWNLINK => .downlink,
            else => return self.invalid(prefix ++ "direction", "unknown_enum_value"),
        };
        return domain.PayloadBinding.make(profile, direction, key.fport) catch self.invalid(prefix ++ "fport", "out_of_range");
    }

    fn inputs(self: *Work, values: []const Payloads.PayloadValueInput) Error![]const wiretype.Leaf.Input {
        if (values.len > wiretype.Schema.max_leaves) return self.invalid("values", "out_of_range");
        const out = try self.arena.alloc(wiretype.Leaf.Input, values.len);
        for (values, out) |value, *input| {
            const given = @as(u8, @intFromBool(value.integer_value != null)) + @intFromBool(value.boolean_value != null) + @intFromBool(value.bytes_value != null);
            if (given != 1) return self.invalid(leafField(value.path), if (given == 0) "missing_value" else "unexpected_value");
            input.* = .{ .path = value.path, .raw = if (value.integer_value) |n| .{ .int = n } else if (value.boolean_value) |b| .{ .bool = b } else .{ .bytes = value.bytes_value.? } };
        }
        return out;
    }

    // ------------------------------------------------------ storage

    const Caller = struct {
        tenant: domain.TenantId,
        idempotency_key: ?[]const u8,
        /// Set for a job that writes.
        audit: ?Store.Management.Context,
    };

    fn perform(self: *Work, db: *Store.T, caller: Caller, job: Job) Error!Response {
        switch (job) {
            .register => |descriptor| return .{ .schema = try self.register(db, caller, descriptor) },
            .get => |wanted| return .{ .schema = try self.toSchema(caller.tenant, try self.find(db, caller.tenant, wanted)) },
            .list => |page| {
                const found = switch (Schemas.list(db, self.arena, caller.tenant, options(page))) {
                    .ok => |found| found,
                    .err => |err| return self.reject(ofSchemas("", err)),
                };
                const schemas = try self.arena.alloc(Payloads.PayloadSchema, found.items.len);
                for (found.items, schemas) |entry, *out| out.* = try self.toSchema(caller.tenant, entry);
                return .{ .schemas = .{ .schemas = schemas, .next_cursor = found.next_cursor } };
            },
            .put_binding => |put| return .{ .binding = try self.putBinding(db, caller, put.key, put.schema, put.expected_revision) },
            .list_bindings => |args| {
                try self.requireProfile(db, caller.tenant, args.device_profile_id);
                const found = switch (Bindings.list(db, self.arena, caller.tenant, args.device_profile_id, options(args.page))) {
                    .ok => |found| found,
                    .err => |err| return self.reject(if (err == .invalid_input) malformed_cursor else ApiErrors.ofManagement(.{ .resource = "payload_binding", .id = "", .field = "" }, err)),
                };
                const bindings = try self.arena.alloc(Payloads.PayloadBinding, found.items.len);
                for (found.items, bindings) |entry, *out| out.* = try self.toBinding(entry);
                return .{ .bindings = .{ .bindings = bindings, .next_cursor = found.next_cursor } };
            },
            .delete_binding => |args| {
                try self.requireProfile(db, caller.tenant, args.key.device_profile_id);
                switch (Bindings.delete(db, self.arena, caller.tenant, caller.audit.?, args.key, args.expected_revision)) {
                    .ok => return .deleted,
                    .err => |err| return self.reject(try self.ofBinding(args.key, "key", err)),
                }
            },
            .decode => |args| {
                const entry = try self.find(db, caller.tenant, args.schema);
                return .{ .decoded = try self.decode(entry, args.payload) };
            },
            .encode => |args| {
                const entry = try self.find(db, caller.tenant, args.schema);
                return .{ .encoded = try self.encode(&entry.schema, args.values) };
            },
        }
    }

    fn register(self: *Work, db: *Store.T, caller: Caller, descriptor: []const u8) Error!Payloads.PayloadSchema {
        const schema = switch (try wiretype.Schema.ofString(self.arena, descriptor)) {
            .ok => |schema| schema,
            .err => |err| return self.invalid(err.pointer, err.code()),
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wiretype.Canonical.toString(&schema), &digest, .{});
        const idempotency: ?Store.Management.Idempotency = if (caller.idempotency_key) |key| .{ .key = key, .fingerprint = &digest } else null;
        const registered = Schemas.register(db, self.arena, caller.tenant, caller.audit.?, idempotency, null, &schema) catch return self.reject(.internal);
        return switch (registered) {
            .ok => |entry| self.toSchema(caller.tenant, entry),
            .err => |err| self.reject(ofSchemas("", err)),
        };
    }

    /// The tenant's schema version, which must have the pinned hash if any.
    fn find(self: *Work, db: *Store.T, tenant: domain.TenantId, wanted: Pin) Error!Schemas.Entry {
        const id = try std.fmt.allocPrint(self.arena, "{s}/{d}", .{ wanted.schema_id, wanted.version });
        const entry = switch (Schemas.find(db, self.arena, tenant, wanted.schema_id, wanted.version)) {
            .ok => |entry| entry,
            .err => |err| return self.reject(ofSchemas(id, err)),
        };
        if (wanted.content_hash) |hash| if (!std.mem.eql(u8, hash, &entry.reference.content_hash)) return self.reject(ofSchemas(id, .not_found));
        return entry;
    }

    fn requireProfile(self: *Work, db: *Store.T, tenant: domain.TenantId, id: domain.ResourceId) Error!void {
        switch (Store.Management.DeviceProfiles.get(db, self.arena, tenant, id)) {
            .ok => {},
            .err => |err| return self.reject(ApiErrors.ofManagement(.{ .resource = "device_profile", .id = try self.arena.dupe(u8, id.toString()), .field = "device_profile_id" }, err)),
        }
    }

    fn putBinding(self: *Work, db: *Store.T, caller: Caller, key: domain.PayloadBinding, schema: Pin, expected: ?domain.Revision) Error!Payloads.PayloadBinding {
        // Storage does not say which row is missing. One worker makes all
        // writes, so what is found here is still there for `put`.
        try self.requireProfile(db, caller.tenant, key.device_profile_id);
        _ = try self.find(db, caller.tenant, schema);
        switch (Bindings.put(db, self.arena, caller.tenant, caller.audit.?, key, expected, schema.schema_id, schema.version)) {
            .ok => |entry| return self.toBinding(entry),
            .err => |err| {
                if (err == .conflict and expected == null) return self.reject(.{ .conflict = .{ .already_exists = err.conflict.current_revision } });
                return self.reject(try self.ofBinding(key, "binding", err));
            },
        }
    }

    fn ofBinding(self: *Work, key: domain.PayloadBinding, field: []const u8, err: Store.Management.Error) Allocator.Error!ApiError {
        return ApiErrors.ofManagement(.{ .resource = "payload_binding", .id = try Bindings.keyText(self.arena, key), .field = field }, err);
    }

    // ------------------------------------------------------- codecs

    fn decode(self: *Work, entry: Schemas.Entry, payload: []const u8) Error!Payloads.PayloadDecode {
        const schema = try self.arena.create(Payloads.PayloadSchemaRef);
        schema.* = try self.toRef(entry.reference);
        const decoded = switch (try wiretype.Interp.decode(self.arena, &entry.schema, payload)) {
            .ok => |decoded| decoded,
            .err => |err| {
                const failure = try self.arena.create(Payloads.PayloadError);
                failure.* = .{
                    .code = err.code(),
                    .byte_offset = @intCast(err.location.byte_offset),
                    .bit_offset = if (err.location.bit_offset) |bit| @intCast(bit) else null,
                    .path = if (err.location.path.len == 0) null else err.location.path,
                };
                return .{ .status = .FAILED, .schema = schema, .@"error" = failure };
            },
        };
        const values = try self.arena.alloc(Payloads.DecodedValue, decoded.leaves.len);
        for (decoded.leaves, values) |leaf, *out| out.* = toValue(leaf);
        return .{ .status = .DECODED, .schema = schema, .values = values, .consumed_bytes = @intCast(decoded.consumed_bytes) };
    }

    fn encode(self: *Work, schema: *const wiretype.Schema, values: []const wiretype.Leaf.Input) Error![]const u8 {
        const value = switch (try wiretype.Leaf.toValue(self.arena, schema, values)) {
            .ok => |value| value,
            .err => |err| return self.invalid(leafField(err.path), err.code()),
        };
        return switch (try wiretype.Interp.encode(self.arena, schema, value)) {
            .ok => |payload| payload,
            .err => |err| self.invalid(leafField(err.path), err.code()),
        };
    }

    // ---------------------------------------------------- responses

    fn timestamp(self: *Work, text: []const u8) error{Rejected}!Common.Timestamp {
        return Timestamp.ofSql(text) orelse self.reject(.internal);
    }

    fn toRef(self: *Work, reference: domain.PayloadSchemaRef) Allocator.Error!Payloads.PayloadSchemaRef {
        return .{ .schema_id = reference.schema_id, .version = @intCast(reference.version), .content_hash = try self.arena.dupe(u8, &reference.content_hash) };
    }

    fn toSchema(self: *Work, tenant: domain.TenantId, entry: Schemas.Entry) Error!Payloads.PayloadSchema {
        return .{
            .ref = try self.toRef(entry.reference),
            .tenant_id = try self.arena.dupe(u8, tenant.toString()),
            .format = Schemas.format,
            .descriptor = wiretype.Canonical.toString(&entry.schema),
            .created_at = try self.timestamp(entry.created_at),
        };
    }

    fn toBinding(self: *Work, entry: Bindings.Entry) Error!Payloads.PayloadBinding {
        return .{
            .device_profile_id = try self.arena.dupe(u8, entry.key.device_profile_id.toString()),
            .direction = switch (entry.key.direction) {
                .uplink => .UPLINK,
                .downlink => .DOWNLINK,
            },
            .fport = @intCast(entry.key.fport),
            .schema = try self.toRef(entry.reference),
            .revision = entry.revision.toInt64(),
            .created_at = try self.timestamp(entry.created_at),
            .updated_at = try self.timestamp(entry.updated_at),
        };
    }
};

const malformed_cursor = ApiError.invalidArg("page.cursor", "malformed");

fn options(page: Validate.Page) Store.Management.ListOptions {
    return .{ .limit = @intCast(page.limit), .cursor = page.cursor };
}

fn ofSchemas(id: []const u8, err: Schemas.SchemaError) ApiError {
    return switch (err) {
        .not_found => .{ .not_found = .{ .resource = "payload_schema", .id = id } },
        .conflict => |conflict| switch (conflict) {
            .immutable_version => .{ .conflict = .immutable_version },
        },
        .idempotency_key_reused => .{ .conflict = .idempotency_key_reused },
        .quota_exceeded => ApiError.invalidArg("descriptor", "quota_exceeded"),
        // The rest of the input is checked before it gets to storage.
        .invalid_input => malformed_cursor,
        .unavailable => .{ .unavailable = .storage_unavailable },
    };
}

/// The field to blame for a leaf; the root stands for the whole list.
fn leafField(path: []const u8) []const u8 {
    return if (path.len == 0) "values" else path;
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

fn CallState(comptime Call: type) type {
    return struct {
        const Self = @This();
        const Support = call_support.Lifecycle(Self, .{ .Response = Response, .Declared = Declared, .Rpc = Payloads.PayloadSchemaService, .Dispatcher = Payloads.PayloadSchemaService.AsyncDispatcher(Handler, Call) }, rpc_names);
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
        arguments: Arguments = undefined,
        job: Job = undefined,
        auth_pending: bool = true,
        store_pending: bool = false,
        completed: bool = false,
        handler_done: ?*const fn (*Operation, anyerror!Result(Response, ApiError)) void = null,
        authorized: ?RequestContext.Authorized = null,
        management_context: ?Store.Management.Context = null,

        pub const storageDone = Support.finishStore;

        fn begin(self: *Self, scope: Scope, arguments: Arguments) void {
            self.arguments = arguments;
            Support.begin(self, .tenant_scoped, scope, null);
        }

        pub fn run(self: *Self) Allocator.Error!void {
            var work: Work = .{ .arena = Support.arena(self) };
            self.job = work.parse(self.arguments) catch |err| switch (err) {
                error.Rejected => return Support.finishApi(self, work.failure),
                error.OutOfMemory => return error.OutOfMemory,
            };
            Support.startManagementStore(self, self.job.mode());
        }

        pub fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            var work: Work = .{ .arena = Support.arena(self) };
            const caller: Work.Caller = .{ .tenant = self.authorized.?.tenant, .idempotency_key = self.authorized.?.idempotency_key, .audit = self.management_context };
            const response = work.perform(db, caller, self.job) catch |err| switch (err) {
                error.Rejected => return .{ .ok = .{ .err = work.failure } },
                error.OutOfMemory => return error.OutOfMemory,
            };
            return .{ .ok = .{ .ok = response } };
        }

        pub fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "payload_schema", .id = "", .field = "" }, err);
        }

        pub fn sendResponse(self: *Self, value: Response) void {
            switch (self.method) {
                inline .register, .get => |method| Support.sendOk(self, method, value.schema),
                .list => Support.sendOk(self, .list, value.schemas),
                .put_binding => Support.sendOk(self, .put_binding, value.binding),
                .list_bindings => Support.sendOk(self, .list_bindings, value.bindings),
                .delete_binding => Support.sendOk(self, .delete_binding, {}),
                .decode => Support.sendOk(self, .decode, value.decoded),
                .encode => Support.sendOk(self, .encode, value.encoded),
            }
        }
    };
}

const testing = std.testing;
const schema_support = @import("../store/test/schema_support.zig");
const store_support = @import("../store/test/support.zig");

/// A store with the rows of `schema_support.fixture`, and one caller.
const Bench = struct {
    path: store_support.TempPath = .{},
    db: Store.T = undefined,
    arena_state: std.heap.ArenaAllocator = .init(testing.allocator),
    caller: Work.Caller = .{
        .tenant = store_support.tenant("alpha"),
        .idempotency_key = null,
        .audit = .{ .key_id = store_support.resourceId("key"), .request_id = "request-1", .correlation_id = store_support.parse(domain.CorrelationId.ofInt64(1)), .now_ms = 1000 },
    },

    const sensor = "{\"format\":\"wiretype/1\",\"id\":\"sensor\",\"version\":1,\"byte_order\":\"big\",\"max_length\":8,\"fields\":[" ++
        "{\"name\":\"temp\",\"type\":{\"kind\":\"int\",\"bits\":16},\"scale\":\"0.01\",\"unit\":\"Cel\"}," ++
        "{\"name\":\"open\",\"type\":{\"kind\":\"bool\"}},{\"name\":\"tag\",\"type\":{\"kind\":\"bytes\",\"length\":2}}]}";
    const key: Payloads.PayloadBindingKey = .{ .device_profile_id = "profile", .direction = .UPLINK, .fport = 7 };
    const ref: Payloads.PayloadSchemaRef = .{ .schema_id = "sensor", .version = 1 };

    fn init(self: *Bench) !void {
        try self.path.init();
        self.db = try store_support.openDb(self.path.path);
        try self.db.exec(schema_support.fixture);
    }

    fn deinit(self: *Bench) void {
        self.db.close();
        self.arena_state.deinit();
        self.path.deinit();
    }

    fn call(self: *Bench, arguments: Arguments) Allocator.Error!Result(Response, ApiError) {
        var work: Work = .{ .arena = self.arena_state.allocator() };
        const job = work.parse(arguments) catch |err| return failed(&work, err);
        return .{ .ok = work.perform(&self.db, self.caller, job) catch |err| return failed(&work, err) };
    }

    fn failed(work: *Work, err: Work.Error) Allocator.Error!Result(Response, ApiError) {
        return switch (err) {
            error.Rejected => .{ .err = work.failure },
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn ok(self: *Bench, arguments: Arguments) !Response {
        return switch (try self.call(arguments)) {
            .ok => |response| response,
            .err => |err| {
                std.debug.print("unexpected failure: {any}\n", .{err});
                return error.UnexpectedFailure;
            },
        };
    }

    fn expectError(self: *Bench, expected: ApiError, arguments: Arguments) !void {
        switch (try self.call(arguments)) {
            .ok => return error.ExpectedFailure,
            .err => |err| try testing.expectEqualDeep(expected, err),
        }
    }

    fn put(schema: Payloads.PayloadSchemaRef, expected_revision: ?i64) Payloads.PayloadBindingWrite {
        return .{ .key = key, .schema = schema, .expected_revision = expected_revision };
    }
};

fn missing(resource: []const u8, id: []const u8) ApiError {
    return .{ .not_found = .{ .resource = resource, .id = id } };
}

test "payload schemas are registered, read and listed" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const registered = (try bench.ok(.{ .register = Bench.sensor })).schema;
    try testing.expectEqualStrings("sensor", registered.ref.schema_id);
    try testing.expectEqualStrings("alpha", registered.tenant_id);
    try testing.expectEqual(1000, registered.created_at);
    try testing.expectEqualDeep(registered, (try bench.ok(.{ .register = registered.descriptor })).schema);
    try testing.expectEqualDeep(registered, (try bench.ok(.{ .get = .{ .schema_id = "sensor", .version = 1 } })).schema);
    const page = (try bench.ok(.{ .list = null })).schemas;
    try testing.expectEqualDeep(&[_]Payloads.PayloadSchema{registered}, page.schemas);
    try testing.expectEqual(null, page.next_cursor);

    const arena = bench.arena_state.allocator();
    const other = try std.mem.replaceOwned(u8, arena, Bench.sensor, "temp", "heat");
    try bench.expectError(.{ .conflict = .immutable_version }, .{ .register = other });
    bench.caller.idempotency_key = "retry-1";
    _ = try bench.ok(.{ .register = Bench.sensor });
    try bench.expectError(.{ .conflict = .idempotency_key_reused }, .{ .register = other });

    const invalid = ApiError.invalidArg;
    try bench.expectError(invalid("/fields/0/scale", "invalid_decimal"), .{ .register = try std.mem.replaceOwned(u8, arena, Bench.sensor, "0.01", "1e5") });
    const long = try arena.alloc(u8, max_descriptor_bytes + 1);
    @memset(long, ' ');
    try bench.expectError(invalid("", "limit_exceeded"), .{ .register = long });
    try bench.expectError(invalid("schema_id", "malformed"), .{ .get = .{ .schema_id = "Sensor", .version = 1 } });
    try bench.expectError(invalid("version", "out_of_range"), .{ .get = .{ .schema_id = "sensor", .version = 0 } });
    try bench.expectError(invalid("page.cursor", "malformed"), .{ .list = &.{ .cursor = "nonsense" } });
    try bench.expectError(missing("payload_schema", "sensor/2"), .{ .get = .{ .schema_id = "sensor", .version = 2 } });
    bench.caller.tenant = store_support.tenant("beta");
    try bench.expectError(missing("payload_schema", "sensor/1"), .{ .get = .{ .schema_id = "sensor", .version = 1 } });
}

test "payload bindings are created, replaced, listed and deleted" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const schema = (try bench.ok(.{ .register = Bench.sensor })).schema;
    const created = (try bench.ok(.{ .put_binding = &Bench.put(Bench.ref, null) })).binding;
    try testing.expectEqual(1, created.revision);
    try testing.expectEqualDeep(schema.ref, created.schema);
    try testing.expectEqualDeep(&[_]Payloads.PayloadBinding{created}, (try bench.ok(.{ .list_bindings = .{ .device_profile_id = "profile" } })).bindings.bindings);

    const first = schema_support.revision(1);
    try bench.expectError(.{ .conflict = .{ .already_exists = first } }, .{ .put_binding = &Bench.put(Bench.ref, null) });
    try testing.expectEqual(2, (try bench.ok(.{ .put_binding = &Bench.put(schema.ref, 1) })).binding.revision);
    const second = schema_support.revision(2);
    try bench.expectError(.{ .conflict = .{ .revision_mismatch = second } }, .{ .put_binding = &Bench.put(Bench.ref, 1) });
    try bench.expectError(.{ .conflict = .{ .revision_mismatch = second } }, .{ .delete_binding = .{ .key = &Bench.key, .expected_revision = 1 } });

    // A missing row is named, whichever it is.
    const wrong_hash = "sha256:" ++ @as([64]u8, @splat('0'));
    try bench.expectError(missing("payload_schema", "sensor/1"), .{ .put_binding = &Bench.put(.{ .schema_id = "sensor", .version = 1, .content_hash = wrong_hash }, 2) });
    try bench.expectError(missing("payload_schema", "sensor/9"), .{ .put_binding = &Bench.put(.{ .schema_id = "sensor", .version = 9 }, 2) });
    var elsewhere = Bench.put(Bench.ref, null);
    elsewhere.key.device_profile_id = "nowhere";
    try bench.expectError(missing("device_profile", "nowhere"), .{ .put_binding = &elsewhere });
    try bench.expectError(missing("device_profile", "nowhere"), .{ .list_bindings = .{ .device_profile_id = "nowhere" } });
    try bench.expectError(missing("device_profile", "nowhere"), .{ .delete_binding = .{ .key = &elsewhere.key, .expected_revision = 1 } });
    _ = try bench.ok(.{ .delete_binding = .{ .key = &Bench.key, .expected_revision = 2 } });
    try bench.expectError(missing("payload_binding", "profile/uplink/7"), .{ .delete_binding = .{ .key = &Bench.key, .expected_revision = 2 } });
    try bench.expectError(missing("payload_binding", "profile/uplink/7"), .{ .put_binding = &Bench.put(Bench.ref, 2) });

    for ([_]i32{ 0, 224 }) |fport| {
        var wrong = Bench.put(Bench.ref, null);
        wrong.key.fport = fport;
        try bench.expectError(ApiError.invalidArg("binding.key.fport", "out_of_range"), .{ .put_binding = &wrong });
        try bench.expectError(ApiError.invalidArg("key.fport", "out_of_range"), .{ .delete_binding = .{ .key = &wrong.key, .expected_revision = 1 } });
    }
}

test "a payload is decoded and encoded without storing it" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const schema = (try bench.ok(.{ .register = Bench.sensor })).schema;
    const payload = "\x08\x66\x01\xab\xcd";
    const decoded = (try bench.ok(.{ .decode = .{ .schema = &Bench.ref, .payload = payload } })).decoded;
    try testing.expectEqualDeep(Payloads.PayloadDecode{
        .status = .DECODED,
        .schema = &schema.ref,
        .values = &.{
            .{ .path = "temp", .kind = .INTEGER, .integer_value = 2150, .normalized_decimal = "21.5", .normalized_value = 21.5, .unit = "Cel" },
            .{ .path = "open", .kind = .BOOLEAN, .boolean_value = true },
            .{ .path = "tag", .kind = .BYTES, .bytes_value = "\xab\xcd" },
        },
        .consumed_bytes = 5,
    }, decoded);
    const failed = (try bench.ok(.{ .decode = .{ .schema = &Bench.ref, .payload = payload[0..3] } })).decoded;
    try testing.expectEqualDeep(Payloads.PayloadDecode{ .status = .FAILED, .schema = &schema.ref, .@"error" = &.{ .code = "truncated", .byte_offset = 3, .path = "tag" } }, failed);
    try bench.expectError(ApiError.invalidArg("schema.content_hash", "malformed"), .{ .decode = .{ .schema = &.{ .schema_id = "sensor", .version = 1, .content_hash = "sha256:no" }, .payload = payload } });

    const values = [_]Payloads.PayloadValueInput{
        .{ .path = "temp", .integer_value = 2150 },
        .{ .path = "open", .boolean_value = true },
        .{ .path = "tag", .bytes_value = "\xab\xcd" },
    };
    try testing.expectEqualStrings(payload, (try bench.ok(.{ .encode = .{ .schema = &Bench.ref, .values = &values } })).encoded);
    const Case = struct { []const Payloads.PayloadValueInput, []const u8, []const u8 };
    const too_many: [wiretype.Schema.max_leaves + 1]Payloads.PayloadValueInput = @splat(values[0]);
    for ([_]Case{
        .{ values[0..2], "tag", "missing_value" },
        .{ &.{.{ .path = "nope", .integer_value = 1 }}, "nope", "unknown_path" },
        .{ &.{ .{ .path = "temp", .integer_value = 40_000 }, values[1], values[2] }, "temp", "out_of_range" },
        .{ &.{.{ .path = "temp" }}, "temp", "missing_value" },
        .{ &.{.{ .path = "temp", .integer_value = 1, .boolean_value = true }}, "temp", "unexpected_value" },
        .{ &too_many, "values", "out_of_range" },
    }) |case| try bench.expectError(ApiError.invalidArg(case[1], case[2]), .{ .encode = .{ .schema = &Bench.ref, .values = case[0] } });
}
