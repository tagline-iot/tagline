//! A `Host` that prints each call with its arguments and result size, then
//! passes it to another host: `tagline-fn run --trace` and `tagline-fn
//! replay` (ADR-0012 Replay). Values are not printed, only their sizes.

const std = @import("std");
const quickjs = @import("quickjs");
const kvstore = @import("kvstore");
const host_mod = @import("host.zig");

const documents = kvstore.documents;
const Host = host_mod.Host;
const Error = host_mod.Error;

pub const TracingHost = struct {
    inner: Host,
    /// Lines go here, flushed after each call.
    out: *std.Io.Writer,
    started_ns: u64 = 0,
    /// A trace line could not be written. The call itself goes on: tracing
    /// must not change what the function sees. The runner reports it.
    output_failed: bool = false,

    pub fn host(self: *TracingHost) Host {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Host.VTable{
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

    fn of(ptr: *anyopaque) *TracingHost {
        return @ptrCast(@alignCast(ptr));
    }

    /// `[host] kv.get "user/1"`; the result follows from `done`.
    fn start(self: *TracingHost, comptime call: []const u8, comptime format: []const u8, args: anytype) void {
        self.out.print("[host] " ++ call ++ " " ++ format, args) catch {
            self.output_failed = true;
        };
        self.started_ns = quickjs.monotonicNs();
    }

    /// ` -> <result> (<ms> ms)` and the end of the line.
    fn done(self: *TracingHost, comptime format: []const u8, args: anytype) void {
        const us = (quickjs.monotonicNs() -| self.started_ns) / std.time.ns_per_us;
        self.out.print(" -> " ++ format ++ " ({d}.{d:0>3} ms)\n", args ++ .{ us / 1000, us % 1000 }) catch {
            self.output_failed = true;
        };
        self.out.flush() catch {
            self.output_failed = true;
        };
    }

    fn failed(self: *TracingHost, err: anyerror) void {
        self.done("error {s}", .{@errorName(err)});
    }

    fn kvGet(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        const self = of(ptr);
        self.start("kv.get", "\"{s}\"", .{key});
        const value = self.inner.kvGet(allocator, key) catch |err| {
            self.failed(err);
            return err;
        };
        if (value) |bytes| self.done("{d} bytes", .{bytes.len}) else self.done("null", .{});
        return value;
    }

    fn kvPut(ptr: *anyopaque, key: []const u8, value: []const u8) Error!void {
        const self = of(ptr);
        self.start("kv.put", "\"{s}\" {d} bytes", .{ key, value.len });
        self.inner.kvPut(key, value) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("ok", .{});
    }

    fn kvDelete(ptr: *anyopaque, key: []const u8) Error!bool {
        const self = of(ptr);
        self.start("kv.delete", "\"{s}\"", .{key});
        const deleted = self.inner.kvDelete(key) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{}", .{deleted});
        return deleted;
    }

    fn kvIncrement(ptr: *anyopaque, key: []const u8, by: i64) Error!i64 {
        const self = of(ptr);
        self.start("kv.increment", "\"{s}\" by {d}", .{ key, by });
        const next = self.inner.kvIncrement(key, by) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d}", .{next});
        return next;
    }

    fn kvScan(ptr: *anyopaque, allocator: std.mem.Allocator, prefix: []const u8, limit: usize) Error![]host_mod.ScanEntry {
        const self = of(ptr);
        self.start("kv.scan", "\"{s}\" limit {d}", .{ prefix, limit });
        const entries = self.inner.kvScan(allocator, prefix, limit) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} entries", .{entries.len});
        return entries;
    }

    fn publish(ptr: *anyopaque, destination: []const u8, event_type: []const u8, payload: host_mod.Payload) Error![32]u8 {
        const self = of(ptr);
        self.start("publish", "\"{s}\" \"{s}\" {d} bytes", .{ destination, event_type, (payload.raw orelse payload.json).len });
        const id = self.inner.publish(destination, event_type, payload) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{s}", .{&id});
        return id;
    }

    fn begin(ptr: *anyopaque) Error!void {
        const self = of(ptr);
        self.start("transaction.begin", "", .{});
        self.inner.begin() catch |err| {
            self.failed(err);
            return err;
        };
        self.done("ok", .{});
    }

    fn commit(ptr: *anyopaque) Error!void {
        const self = of(ptr);
        self.start("transaction.commit", "", .{});
        self.inner.commit() catch |err| {
            self.failed(err);
            return err;
        };
        self.done("ok", .{});
    }

    fn rollback(ptr: *anyopaque) void {
        const self = of(ptr);
        self.start("transaction.rollback", "", .{});
        self.inner.rollback();
        self.done("ok", .{});
    }

    fn docGet(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, include_json: []const u8) Error!?[]u8 {
        const self = of(ptr);
        self.start("db.get", "\"{s}/{s}\"{s}{s}", .{ collection, id, if (include_json.len > 0) " include " else "", include_json });
        const json = self.inner.docGet(allocator, collection, id, include_json) catch |err| {
            self.failed(err);
            return err;
        };
        if (json) |bytes| self.done("{d} bytes", .{bytes.len}) else self.done("null", .{});
        return json;
    }

    fn docWrite(ptr: *anyopaque, op: documents.WriteOp) Error!?documents.Write {
        const self = of(ptr);
        switch (op) {
            .create => |w| self.start("db.create", "\"{s}/{s}\" {d} bytes", .{ w.collection, w.id, w.data.len }),
            .set => |w| self.start("db.set", "\"{s}/{s}\" {d} bytes", .{ w.collection, w.id, w.data.len }),
            .update => |w| self.start("db.update", "\"{s}/{s}\" {d} bytes", .{ w.collection, w.id, w.patch.len }),
            .delete => |w| self.start("db.delete", "\"{s}/{s}\"", .{ w.collection, w.id }),
        }
        const written = self.inner.docWrite(op) catch |err| {
            self.failed(err);
            return err;
        };
        if (written) |w| self.done("version {d}", .{w.version}) else self.done("null", .{});
        return written;
    }

    fn docQuery(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, spec_json: []const u8) Error![]u8 {
        const self = of(ptr);
        self.start("db.query", "\"{s}\" {s}", .{ collection, spec_json });
        const json = self.inner.docQuery(allocator, collection, spec_json) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} bytes", .{json.len});
        return json;
    }

    fn docGetMany(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, ids_json: []const u8) Error![]u8 {
        const self = of(ptr);
        self.start("db.getMany", "\"{s}\" {s}", .{ collection, ids_json });
        const json = self.inner.docGetMany(allocator, collection, ids_json) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} bytes", .{json.len});
        return json;
    }

    fn secretGet(ptr: *anyopaque, allocator: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        const self = of(ptr);
        self.start("secrets.get", "\"{s}\"", .{name});
        const value = self.inner.secretGet(allocator, name) catch |err| {
            self.failed(err);
            return err;
        };
        if (value) |bytes| self.done("{d} bytes", .{bytes.len}) else self.done("null", .{});
        return value;
    }

    fn keySet(ptr: *anyopaque, allocator: std.mem.Allocator, uri: []const u8, refresh: bool) Error![]u8 {
        const self = of(ptr);
        self.start("jwks", "{s}{s}", .{ uri, if (refresh) " (refresh)" else "" });
        const json = self.inner.keySet(allocator, uri, refresh) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} bytes", .{json.len});
        return json;
    }

    fn workflowStart(ptr: *anyopaque, name: []const u8, run_id: []const u8, input_json: []const u8) Error!void {
        const self = of(ptr);
        self.start("workflow.start", "\"{s}\" run {s}", .{ name, run_id });
        self.inner.workflowStart(name, run_id, input_json) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} bytes of input", .{input_json.len});
    }

    fn streamToken(ptr: *anyopaque, allocator: std.mem.Allocator, channels: []const u8, ttl_ms: i64, send: bool) Error![]u8 {
        const self = of(ptr);
        self.start("streamToken", "\"{s}\" ttl {d} ms{s}", .{ channels, ttl_ms, if (send) " send" else "" });
        const token = self.inner.streamToken(allocator, channels, ttl_ms, send) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} bytes", .{token.len});
        return token;
    }

    fn streamSubscribers(ptr: *anyopaque, allocator: std.mem.Allocator, pattern: []const u8) Error![]u8 {
        const self = of(ptr);
        self.start("streamSubscribers", "\"{s}\"", .{pattern});
        const json = self.inner.streamSubscribers(allocator, pattern) catch |err| {
            self.failed(err);
            return err;
        };
        self.done("{d} bytes", .{json.len});
        return json;
    }
};

test "each host call is printed with its arguments and result size" {
    const testing = std.testing;
    const runtime = @import("runtime.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "local.db" });
    defer testing.allocator.free(path);
    var store = try kvstore.Store.open(testing.allocator, path, &.{});
    defer store.close();

    const grants = runtime.Grants{ .kv_read = true, .kv_write = true };
    var local = host_mod.LocalHost{ .allocator = testing.allocator, .store = &store, .tenant = "local", .function_name = "f", .grants = grants, .limits = .{} };
    defer local.finish();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var tracing = TracingHost{ .inner = local.host(), .out = &out.writer };

    var outcome = runtime.invoke(testing.allocator, .{
        .source =
        \\import { kv } from "tagline:data";
        \\export async function handler() {
        \\  await kv.put("a", { n: 1 });
        \\  await kv.get("a");
        \\  await kv.get("missing");
        \\  await kv.put("", 1).catch(() => {});
        \\  return 1;
        \\}
        ,
        .context = .{ .invocation_id = "local", .function_name = "f", .tenant = "local", .trigger = "cli" },
        .grants = grants,
        .host = tracing.host(),
    });
    defer outcome.deinit();
    try testing.expect(outcome.failure == null);

    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    const expected = [_][]const u8{
        "[host] kv.put \"a\" 8 bytes -> ok (",
        "[host] kv.get \"a\" -> 8 bytes (",
        "[host] kv.get \"missing\" -> null (",
    };
    for (expected) |prefix| {
        const line = lines.next() orelse return error.TestUnexpectedResult;
        if (!std.mem.startsWith(u8, line, prefix)) {
            std.debug.print("line: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
    // Whatever the empty key does, the trace says it.
    const last = lines.next() orelse "";
    try testing.expect(last.len == 0 or std.mem.startsWith(u8, last, "[host] kv.put \"\""));
}

test "a trace line that cannot be written is recorded and the call goes on" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "local.db" });
    defer testing.allocator.free(path);
    var store = try kvstore.Store.open(testing.allocator, path, &.{});
    defer store.close();

    var local = host_mod.LocalHost{ .allocator = testing.allocator, .store = &store, .tenant = "local", .function_name = "f", .grants = .{ .kv_read = true, .kv_write = true }, .limits = .{} };
    defer local.finish();
    // Too small for even the first line.
    var buffer: [4]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var tracing = TracingHost{ .inner = local.host(), .out = &out };
    const traced = tracing.host();

    try traced.kvPut("a", "1");
    const value = (try traced.kvGet(testing.allocator, "a")).?;
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("1", value);
    try testing.expect(tracing.output_failed);
}
