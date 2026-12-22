//! Marshals blocking Lambda worker RPC calls onto the server's libuv loop.
//! The dispatcher owns protocol selection and must complete each request once.

const std = @import("std");
const uv = @import("../../lib/uv.zig");

pub const Request = struct {
    bridge: *Bridge,
    tenant_id: []const u8,
    service: []const u8,
    method: []const u8,
    args_json: []const u8,
    allocator: std.mem.Allocator,
    done: std.Io.Event = .unset,
    result: ?[]u8 = null,
    failed: bool = false,
    next: ?*Request = null,
};

pub const Dispatcher = struct {
    context: ?*anyopaque = null,
    dispatch: *const fn (context: ?*anyopaque, request: *Request) void,
};

pub const Bridge = struct {
    allocator: std.mem.Allocator,
    loop: uv.Loop,
    io_backend: std.Io.Threaded,
    mutex: std.Io.Mutex = .init,
    head: ?*Request = null,
    tail: ?*Request = null,
    stopping: bool = false,
    async_memory: *uv.c.uv_async_t,
    async: uv.Async,
    dispatcher: Dispatcher,

    pub fn init(allocator: std.mem.Allocator, loop: uv.Loop, dispatcher: Dispatcher) !*Bridge {
        const self = try allocator.create(Bridge);
        errdefer allocator.destroy(self);
        const async_memory = try allocator.create(uv.c.uv_async_t);
        errdefer allocator.destroy(async_memory);
        self.* = .{
            .allocator = allocator,
            .loop = loop,
            .io_backend = std.Io.Threaded.init(allocator, .{}),
            .async_memory = async_memory,
            .async = undefined,
            .dispatcher = dispatcher,
        };
        errdefer self.io_backend.deinit();
        self.async = try uv.Async.init(async_memory, loop, onAsync);
        self.async.setData(self);
        return self;
    }

    pub fn deinit(self: *Bridge) void {
        self.mutex.lockUncancelable(self.io_backend.io());
        self.stopping = true;
        const pending = self.head;
        self.head = null;
        self.tail = null;
        self.mutex.unlock(self.io_backend.io());
        var current = pending;
        while (current) |request| : (current = request.next) {
            request.failed = true;
            request.done.set(self.io_backend.io());
        }
        self.async.close(onClosed);
        self.loop.run(.nowait) catch {};
        self.io_backend.deinit();
        self.allocator.destroy(self);
    }

    pub fn call(self: *Bridge, allocator: std.mem.Allocator, tenant_id: []const u8, service: []const u8, method: []const u8, args_json: []const u8) anyerror![]u8 {
        var request: Request = .{ .bridge = self, .tenant_id = tenant_id, .service = service, .method = method, .args_json = args_json, .allocator = allocator };
        self.mutex.lockUncancelable(self.io_backend.io());
        if (self.stopping) {
            self.mutex.unlock(self.io_backend.io());
            return error.RpcBridgeStopping;
        }
        self.async.send() catch {
            self.mutex.unlock(self.io_backend.io());
            return error.RpcBridgeUnavailable;
        };
        if (self.tail) |tail| tail.next = &request else self.head = &request;
        self.tail = &request;
        self.mutex.unlock(self.io_backend.io());
        request.done.waitUncancelable(self.io_backend.io());
        if (request.failed) return error.RpcCallFailed;
        return request.result orelse error.RpcCallFailed;
    }

    pub fn complete(request: *Request, result: anyerror![]u8) void {
        if (result) |json| {
            request.result = json;
        } else |_| {
            request.failed = true;
        }
        request.done.set(request.bridge.io_backend.io());
    }

    fn onAsync(handle: *uv.Async) void {
        const self = handle.getData(Bridge) orelse return;
        while (true) {
            self.mutex.lockUncancelable(self.io_backend.io());
            const request = self.head;
            if (request) |item| {
                self.head = item.next;
                if (self.head == null) self.tail = null;
                item.next = null;
            }
            self.mutex.unlock(self.io_backend.io());
            const item = request orelse return;
            self.dispatcher.dispatch(self.dispatcher.context, item);
        }
    }

    fn onClosed(raw: ?*uv.c.uv_handle_t) callconv(.c) void {
        const handle: *uv.c.uv_async_t = @ptrCast(@alignCast(raw.?));
        const self: *Bridge = @ptrCast(@alignCast(handle.data.?));
        self.allocator.destroy(handle);
    }
};
