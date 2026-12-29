//! The sandbox process: confine, report ready, then run invocations sent
//! by the supervisor until the socket closes. Every host call becomes a
//! request to the supervisor, which owns the tenant store and enforces
//! grants; this process opens nothing itself.

const std = @import("std");
const linux = std.os.linux;
const kvstore = @import("kvstore");
const os = @import("os").process;
const host_mod = @import("../host.zig");
const runtime = @import("../runtime.zig");
const ModuleCache = @import("../module_cache.zig").ModuleCache;
const protocol = @import("protocol.zig");
const confine = @import("confine.zig");
const debug = @import("../debug/session.zig");
const channel_mod = @import("../debug/channel.zig");

const documents = kvstore.documents;

/// The supervisor's end of the socketpair.
pub const socket_fd: linux.fd_t = 3;

/// Exit statuses the supervisor interprets.
pub const exit_bad_arguments: u8 = 64;
pub const exit_orphaned: u8 = 65;
pub const exit_confinement_failed: u8 = 66;
pub const exit_protocol: u8 = 67;

/// Self-test failures.
pub const exit_open_allowed: u8 = 70;
pub const exit_socket_allowed: u8 = 71;
pub const exit_fork_survived: u8 = 72;

const Arguments = struct {
    options: confine.Options,
    parent: linux.pid_t,
};

/// `args`: executable, marker, namespace policy, parent pid, address-space
/// limit in bytes.
fn parseArguments(args: []const [*:0]const u8) ?Arguments {
    if (args.len != 5) return null;
    return .{
        .options = .{
            .namespaces = std.meta.stringToEnum(confine.NamespacePolicy, std.mem.span(args[2])) orelse return null,
            .address_space_bytes = std.fmt.parseInt(u64, std.mem.span(args[4]), 10) catch return null,
        },
        .parent = std.fmt.parseInt(linux.pid_t, std.mem.span(args[3]), 10) catch return null,
    };
}

/// Confine, then check the policy from the inside: opening a file and
/// creating a socket fail with EACCES, and `fork` kills the process with
/// SIGSYS. The supervisor expects death by SIGSYS; any exit is a failure.
pub fn selftest(args: []const [*:0]const u8) u8 {
    const parsed = parseArguments(args) orelse return exit_bad_arguments;
    if (os.parentPid() != parsed.parent) return exit_orphaned;
    _ = confine.apply(parsed.options) catch return exit_confinement_failed;
    if (os.openReadOnly("/etc/hostname")) |_| return exit_open_allowed else |err| if (err != error.AccessDenied) return exit_open_allowed;
    if (os.openTcp()) |_| return exit_socket_allowed else |err| if (err != error.AccessDenied) return exit_socket_allowed;
    // The filter kills the process at `fork`: getting past it at all, with
    // a child or with an error, is a failure.
    _ = os.fork() catch return exit_fork_survived;
    return exit_fork_survived;
}

const module_cache_bytes = 16 * 1024 * 1024;

pub fn main(args: []const [*:0]const u8) u8 {
    const parsed = parseArguments(args) orelse return exit_bad_arguments;
    // The supervisor may have died between fork and PR_SET_PDEATHSIG.
    if (os.parentPid() != parsed.parent) return exit_orphaned;

    const report = confine.apply(parsed.options) catch return exit_confinement_failed;
    const allocator = std.heap.c_allocator;
    var ready = protocol.Writer.init(allocator, .ready) catch return exit_protocol;
    ready.byte(@intFromBool(report.namespaces)) catch return exit_protocol;
    protocol.writeAll(socket_fd, ready.frame()) catch return exit_protocol;
    ready.deinit();

    // This process serves one tenant, so its functions may share a cache.
    var module_cache = ModuleCache.init(allocator, module_cache_bytes);
    defer module_cache.deinit();
    while (true) {
        const frame = protocol.readFrame(allocator, socket_fd, null) catch |err| return switch (err) {
            error.EndOfStream => 0,
            else => exit_protocol,
        };
        defer allocator.free(frame.body);
        if (frame.kind != @backingInt(protocol.Kind.invoke)) return exit_protocol;
        serve(allocator, &module_cache, frame.body) catch return exit_protocol;
    }
}

fn serve(allocator: std.mem.Allocator, module_cache: *ModuleCache, body: []const u8) !void {
    var r = protocol.Reader{ .data = body };
    var request = runtime.Request{
        .source = try r.bytes(),
        .filename = try r.bytes(),
        .handler = try r.bytes(),
        .event_json = try r.bytes(),
        .context = .{
            .invocation_id = try r.bytes(),
            .function_name = try r.bytes(),
            .version = try r.int(),
            .tenant = try r.bytes(),
            .trigger = try r.bytes(),
            .attempt = try r.int(),
            .identity = try r.optionalBytes(),
            .trace_id = try r.optionalBytes(),
            .parent_id = try r.optionalBytes(),
            .workflow_json = try r.optionalBytes(),
        },
        .module_cache = module_cache,
    };
    request.limits = try protocol.readStruct(host_mod.Limits, &r);
    const debugged = try r.boolean();
    const source_url = try r.optionalBytes();
    try r.end();

    var link = DebugLink{ .allocator = allocator };
    defer link.deinit();
    var remote = RemoteHost{ .allocator = allocator, .link = if (debugged) &link else null };
    defer remote.deinit();
    request.host = remote.host();
    request.log = .{ .context = &remote, .write = RemoteHost.writeLog };
    var session: debug.Session = undefined;
    if (debugged) {
        session = debug.Session.init(allocator, link.channel());
        session.on_hold = .{ .context = &link, .changed = DebugLink.held };
        session.source_url = source_url;
        request.debug = &session;
    }
    defer if (debugged) session.deinit();
    var outcome = runtime.invoke(allocator, request);
    defer outcome.deinit();
    if (remote.broken) return error.HostUnavailable;

    var w = try protocol.Writer.init(allocator, .done);
    defer w.deinit();
    try w.byte(protocol.failureCode(outcome.failure));
    try w.bytes(outcome.body);
    try w.optionalBytes(outcome.error_code);
    try w.int(@intCast(outcome.duration_ns));
    for (outcome.host_calls.calls, outcome.host_calls.ns) |calls, ns| {
        try w.int(calls);
        try w.int(@intCast(ns));
    }
    try protocol.writeAll(socket_fd, w.frame());
}

/// A debugger client reached through the supervisor (ADR-0013). Its
/// messages can arrive while the sandbox waits for a host call's reply;
/// they are kept until the session asks. The socket is non-blocking, so
/// looking for a message costs one `read`.
const DebugLink = struct {
    allocator: std.mem.Allocator,
    inbox: std.ArrayList([]u8) = .empty,
    closed: bool = false,

    fn deinit(self: *DebugLink) void {
        for (self.inbox.items) |message| self.allocator.free(message);
        self.inbox.deinit(self.allocator);
    }

    fn channel(self: *DebugLink) channel_mod.Channel {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = channel_mod.Channel.VTable{ .send = send, .receive = receive, .poll = poll };

    fn of(context: ?*anyopaque) *DebugLink {
        return @ptrCast(@alignCast(context.?));
    }

    /// Keep a debugger frame; false for any other kind. Takes the body.
    fn take(self: *DebugLink, frame: protocol.Frame) error{OutOfMemory}!bool {
        switch (frame.kind) {
            @backingInt(protocol.Kind.debug_message) => {
                self.inbox.append(self.allocator, frame.body) catch |err| {
                    self.allocator.free(frame.body);
                    return err;
                };
                return true;
            },
            @backingInt(protocol.Kind.debug_close) => {
                self.allocator.free(frame.body);
                self.closed = true;
                return true;
            },
            else => return false,
        }
    }

    fn next(self: *DebugLink, allocator: std.mem.Allocator) channel_mod.Error!?[]u8 {
        if (self.inbox.items.len == 0) return if (self.closed) error.Closed else null;
        const message = self.inbox.orderedRemove(0);
        defer self.allocator.free(message);
        return try allocator.dupe(u8, message);
    }

    /// Keep `frame` or end the link: nothing else may arrive here.
    fn accept(self: *DebugLink, frame: protocol.Frame) channel_mod.Error!void {
        if (!try self.take(frame)) {
            self.allocator.free(frame.body);
            self.closed = true;
            return error.Closed;
        }
    }

    fn send(context: ?*anyopaque, message: []const u8) channel_mod.Error!void {
        const self = of(context);
        if (self.closed) return error.Closed;
        var w = try protocol.Writer.init(self.allocator, .debug_out);
        defer w.deinit();
        try w.raw(message);
        protocol.writeAll(socket_fd, w.frame()) catch return error.Closed;
    }

    fn receive(context: ?*anyopaque, allocator: std.mem.Allocator) channel_mod.Error![]u8 {
        const self = of(context);
        while (true) {
            if (try self.next(allocator)) |message| return message;
            const frame = protocol.readFrame(self.allocator, socket_fd, null) catch return error.Closed;
            try self.accept(frame);
        }
    }

    fn poll(context: ?*anyopaque, allocator: std.mem.Allocator) channel_mod.Error!?[]u8 {
        const self = of(context);
        if (try self.next(allocator)) |message| return message;
        const frame = (protocol.tryReadFrame(self.allocator, socket_fd) catch return error.Closed) orelse return null;
        try self.accept(frame);
        return self.next(allocator);
    }

    /// A hold change the supervisor never hears of ends the link, as a
    /// failed `send` does: the debugger would show the wrong state.
    fn held(context: ?*anyopaque, value: bool) void {
        const self = of(context);
        self.sendHeld(value) catch {
            self.closed = true;
        };
    }

    fn sendHeld(self: *DebugLink, value: bool) channel_mod.Error!void {
        if (self.closed) return error.Closed;
        var w = try protocol.Writer.init(self.allocator, .debug_hold);
        defer w.deinit();
        try w.byte(@intFromBool(value));
        protocol.writeAll(socket_fd, w.frame()) catch return error.Closed;
    }
};

/// A `Host` whose every call is answered by the supervisor.
pub const RemoteHost = struct {
    allocator: std.mem.Allocator,
    /// Keeps debugger messages that arrive while a reply is awaited.
    link: ?*DebugLink = null,
    /// The last reply's body; its slices are valid until the next call.
    reply: ?[]u8 = null,
    /// The connection failed; the process exits after this invocation.
    broken: bool = false,

    fn deinit(self: *RemoteHost) void {
        if (self.reply) |body| self.allocator.free(body);
        self.reply = null;
    }

    pub fn host(self: *RemoteHost) host_mod.Host {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = host_mod.Host.VTable{
        .kv_get = kvGet,
        .kv_put = kvPut,
        .kv_delete = kvDelete,
        .kv_increment = kvIncrement,
        .kv_scan = kvScan,
        .publish = publish,
        .begin = begin,
        .commit = commit,
        .rollback = rollback,
        .doc_get = docGet,
        .doc_write = docWrite,
        .doc_query = docQuery,
        .doc_get_many = docGetMany,
        .secret_get = secretGet,
        .key_set = keySet,
        .stream_token = streamToken,
        .stream_subscribers = streamSubscribers,
        .workflow_start = workflowStart,
    };

    fn of(ptr: *anyopaque) *RemoteHost {
        return @ptrCast(@alignCast(ptr));
    }

    fn start(self: *RemoteHost, op: protocol.Op) host_mod.Error!protocol.Writer {
        var w = try protocol.Writer.init(self.allocator, .call);
        errdefer w.deinit();
        try w.byte(@backingInt(op));
        return w;
    }

    /// Send the call and wait for its reply; the returned reader reads the
    /// reply's payload.
    fn finish(self: *RemoteHost, w: *protocol.Writer) host_mod.Error!protocol.Reader {
        defer w.deinit();
        if (self.broken) return error.HostUnavailable;
        self.deinit();
        protocol.writeAll(socket_fd, w.frame()) catch return self.fail();
        const frame = while (true) {
            const frame = protocol.readFrame(self.allocator, socket_fd, null) catch return self.fail();
            if (self.link) |link| {
                if (link.take(frame) catch return self.fail()) continue;
            }
            break frame;
        };
        self.reply = frame.body;
        if (frame.kind != @backingInt(protocol.Kind.reply)) return self.fail();
        var r = protocol.Reader{ .data = frame.body };
        const status = r.byte() catch return self.fail();
        if (status != 0) return protocol.errorFromCode(status) orelse self.fail();
        return r;
    }

    fn fail(self: *RemoteHost) host_mod.Error {
        self.broken = true;
        return error.HostUnavailable;
    }

    fn decoded(self: *RemoteHost, value: anytype) host_mod.Error!@typeInfo(@TypeOf(value)).error_union.payload {
        return value catch self.fail();
    }

    fn kvGet(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) host_mod.Error!?[]u8 {
        const self = of(ptr);
        var w = try self.start(.kv_get);
        try w.bytes(key);
        var r = try self.finish(&w);
        const value = (try self.decoded(r.optionalBytes())) orelse return null;
        return try allocator.dupe(u8, value);
    }

    fn kvPut(ptr: *anyopaque, key: []const u8, value: []const u8) host_mod.Error!void {
        const self = of(ptr);
        var w = try self.start(.kv_put);
        try w.bytes(key);
        try w.bytes(value);
        _ = try self.finish(&w);
    }

    fn kvDelete(ptr: *anyopaque, key: []const u8) host_mod.Error!bool {
        const self = of(ptr);
        var w = try self.start(.kv_delete);
        try w.bytes(key);
        var r = try self.finish(&w);
        return self.decoded(r.boolean());
    }

    fn kvIncrement(ptr: *anyopaque, key: []const u8, by: i64) host_mod.Error!i64 {
        const self = of(ptr);
        var w = try self.start(.kv_increment);
        try w.bytes(key);
        try w.int(by);
        var r = try self.finish(&w);
        return self.decoded(r.int());
    }

    fn kvScan(ptr: *anyopaque, allocator: std.mem.Allocator, prefix: []const u8, limit: usize) host_mod.Error![]host_mod.ScanEntry {
        const self = of(ptr);
        var w = try self.start(.kv_scan);
        try w.bytes(prefix);
        try w.int(@intCast(limit));
        var r = try self.finish(&w);
        const count = try self.decoded(r.unsigned(u32));
        if (count > limit) return self.fail();
        const entries = try allocator.alloc(host_mod.ScanEntry, count);
        var filled: usize = 0;
        errdefer host_mod.freeScan(allocator, entries[0..filled]);
        for (entries) |*entry| {
            const key = try allocator.dupe(u8, try self.decoded(r.bytes()));
            errdefer allocator.free(key);
            entry.* = .{ .key = key, .value = try allocator.dupe(u8, try self.decoded(r.bytes())) };
            filled += 1;
        }
        return entries;
    }

    fn publish(ptr: *anyopaque, destination: []const u8, event_type: []const u8, payload: host_mod.Payload) host_mod.Error![32]u8 {
        const self = of(ptr);
        var w = try self.start(.publish);
        try w.bytes(destination);
        try w.bytes(event_type);
        try w.bytes(payload.json);
        try w.optionalBytes(payload.raw);
        var r = try self.finish(&w);
        const id = try self.decoded(r.bytes());
        if (id.len != 32) return self.fail();
        return id[0..32].*;
    }

    fn begin(ptr: *anyopaque) host_mod.Error!void {
        const self = of(ptr);
        var w = try self.start(.begin);
        _ = try self.finish(&w);
    }

    fn commit(ptr: *anyopaque) host_mod.Error!void {
        const self = of(ptr);
        var w = try self.start(.commit);
        _ = try self.finish(&w);
    }

    /// The host's rollback reports nothing, so a failure must not pass
    /// unnoticed: a rollback that cannot be sent marks the host broken, as
    /// `finish` does on a transport failure, and every later call fails
    /// with HostUnavailable. A reply with an error status (no transaction
    /// open) leaves nothing to undo.
    fn rollback(ptr: *anyopaque) void {
        const self = of(ptr);
        var w = self.start(.rollback) catch {
            self.broken = true;
            return;
        };
        _ = self.finish(&w) catch {};
    }

    fn docGet(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, include_json: []const u8) host_mod.Error!?[]u8 {
        const self = of(ptr);
        var w = try self.start(.doc_get);
        try w.bytes(collection);
        try w.bytes(id);
        try w.bytes(include_json);
        var r = try self.finish(&w);
        const json = (try self.decoded(r.optionalBytes())) orelse return null;
        return try allocator.dupe(u8, json);
    }

    fn docWrite(ptr: *anyopaque, op: documents.WriteOp) host_mod.Error!?documents.Write {
        const self = of(ptr);
        var w = try self.start(.doc_write);
        try encodeWriteOp(&w, op);
        var r = try self.finish(&w);
        if (!try self.decoded(r.boolean())) return null;
        const kind = try self.decoded(r.byte());
        const change: documents.ChangeOp = switch (kind) {
            0 => .create,
            1 => .update,
            2 => .delete,
            else => return self.fail(),
        };
        return .{ .op = change, .version = try self.decoded(r.int()), .seq = try self.decoded(r.int()) };
    }

    fn secretGet(ptr: *anyopaque, allocator: std.mem.Allocator, name: []const u8) host_mod.Error!?[]u8 {
        const self = of(ptr);
        var w = try self.start(.secret_get);
        try w.bytes(name);
        var r = try self.finish(&w);
        const value = (try self.decoded(r.optionalBytes())) orelse return null;
        return try allocator.dupe(u8, value);
    }

    fn streamToken(ptr: *anyopaque, allocator: std.mem.Allocator, channels: []const u8, ttl_ms: i64, send: bool) host_mod.Error![]u8 {
        const self = of(ptr);
        var w = try self.start(.stream_token);
        try w.bytes(channels);
        try w.int(ttl_ms);
        try w.byte(@intFromBool(send));
        var r = try self.finish(&w);
        return try allocator.dupe(u8, try self.decoded(r.bytes()));
    }

    fn streamSubscribers(ptr: *anyopaque, allocator: std.mem.Allocator, pattern: []const u8) host_mod.Error![]u8 {
        const self = of(ptr);
        var w = try self.start(.stream_subscribers);
        try w.bytes(pattern);
        var r = try self.finish(&w);
        return try allocator.dupe(u8, try self.decoded(r.bytes()));
    }

    fn workflowStart(ptr: *anyopaque, name: []const u8, run_id: []const u8, input_json: []const u8) host_mod.Error!void {
        const self = of(ptr);
        var w = try self.start(.workflow_start);
        try w.bytes(name);
        try w.bytes(run_id);
        try w.bytes(input_json);
        _ = try self.finish(&w);
    }

    fn keySet(ptr: *anyopaque, allocator: std.mem.Allocator, uri: []const u8, refresh: bool) host_mod.Error![]u8 {
        const self = of(ptr);
        var w = try self.start(.key_set);
        try w.bytes(uri);
        try w.byte(@intFromBool(refresh));
        var r = try self.finish(&w);
        return try allocator.dupe(u8, try self.decoded(r.bytes()));
    }

    fn docQuery(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, spec_json: []const u8) host_mod.Error![]u8 {
        const self = of(ptr);
        var w = try self.start(.doc_query);
        try w.bytes(collection);
        try w.bytes(spec_json);
        var r = try self.finish(&w);
        return try allocator.dupe(u8, try self.decoded(r.bytes()));
    }

    fn docGetMany(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, ids_json: []const u8) host_mod.Error![]u8 {
        const self = of(ptr);
        var w = try self.start(.doc_get_many);
        try w.bytes(collection);
        try w.bytes(ids_json);
        var r = try self.finish(&w);
        return try allocator.dupe(u8, try self.decoded(r.bytes()));
    }

    fn writeLog(context: ?*anyopaque, level: runtime.LogLevel, _: *const runtime.Context, message: []const u8, fields: []const u8) void {
        const self: *RemoteHost = @ptrCast(@alignCast(context.?));
        if (self.broken) return;
        var w = protocol.Writer.init(self.allocator, .log) catch return;
        defer w.deinit();
        w.byte(@backingInt(level)) catch return;
        w.bytes(message) catch return;
        w.bytes(fields) catch return;
        protocol.writeAll(socket_fd, w.frame()) catch {
            self.broken = true;
        };
    }
};

pub fn encodeWriteOp(w: *protocol.Writer, op: documents.WriteOp) error{OutOfMemory}!void {
    switch (op) {
        .create => |create| {
            try w.byte(0);
            try w.bytes(create.collection);
            try w.bytes(create.id);
            try w.optionalBytes(create.data);
            try w.optionalInt(null);
        },
        .set => |set| {
            try w.byte(1);
            try w.bytes(set.collection);
            try w.bytes(set.id);
            try w.optionalBytes(set.data);
            try w.optionalInt(set.expected_version);
        },
        .update => |update| {
            try w.byte(2);
            try w.bytes(update.collection);
            try w.bytes(update.id);
            try w.optionalBytes(update.patch);
            try w.optionalInt(update.expected_version);
        },
        .delete => |delete| {
            try w.byte(3);
            try w.bytes(delete.collection);
            try w.bytes(delete.id);
            try w.optionalBytes(null);
            try w.optionalInt(delete.expected_version);
        },
    }
}

pub fn decodeWriteOp(r: *protocol.Reader) protocol.DecodeError!documents.WriteOp {
    const kind = try r.byte();
    const collection = try r.bytes();
    const id = try r.bytes();
    const body = try r.optionalBytes();
    const expected = try r.optionalInt();
    return switch (kind) {
        0 => .{ .create = .{ .collection = collection, .id = id, .data = body orelse return error.Malformed } },
        1 => .{ .set = .{ .collection = collection, .id = id, .data = body orelse return error.Malformed, .expected_version = expected } },
        2 => .{ .update = .{ .collection = collection, .id = id, .patch = body orelse return error.Malformed, .expected_version = expected } },
        3 => .{ .delete = .{ .collection = collection, .id = id, .expected_version = expected } },
        else => error.Malformed,
    };
}
