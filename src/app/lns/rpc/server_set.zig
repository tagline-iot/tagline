//! Own several Thrift listeners serving one stable LNS processor.
//! Bind all configured sockets before accepting on any of them. Stop drains
//! in-flight calls; listener handles close asynchronously and own themselves.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../../../lib/async/async_core.zig");
const uv = @import("../../../lib/uv.zig");
const Thrift = @import("../../../lib/thrift/transport.zig");
const Cli = @import("../cli/config.zig");
const RpcListener = @import("../listeners/rpc_listener.zig");
const ServiceOwner = @import("service_owner.zig");
const Server = @import("server.zig");

const Binding = struct {
    set: *ServerSet,
    index: usize,

    fn dispatch(ctx: *const anyopaque, call: *Thrift.Call) void {
        const self: *const Binding = @ptrCast(@alignCast(ctx));
        self.set.processor.dispatch(call);
    }

    fn onStopped(server: *Thrift.Server) void {
        const self: *const Binding = @ptrCast(@alignCast(server.dispatch.ctx));
        self.set.serverStopped(self.index, server);
    }
};

const Slot = struct {
    binding: Binding,
    listener: ?*Thrift.Listener = null,
    server: ?*Thrift.Server = null,
};

pub const ServerSet = struct {
    gpa: Allocator,
    slots: []Slot,
    processor: @import("processor.zig").Processor(Thrift.Call),
    active_servers: usize = 0,
    stopping: bool = false,

    /// Bind every configured endpoint while retaining the processor at this
    /// stable address. The `ServiceOwner` and all of its dependencies must
    /// remain alive and stationary until this set drains.
    pub fn init(
        self: *ServerSet,
        gpa: Allocator,
        loop: uv.Loop,
        configs: []const Cli.Rpc,
        owner: *const ServiceOwner.Owner,
        backlog: c_int,
    ) anyerror!void {
        if (configs.len == 0) return error.InvalidArgument;
        const slots = try gpa.alloc(Slot, configs.len);
        for (slots, 0..) |*slot, i| slot.* = .{ .binding = .{ .set = self, .index = i } };
        self.* = .{
            .gpa = gpa,
            .slots = slots,
            .processor = owner.processor(),
        };
        for (configs, slots) |config, *slot| {
            slot.listener = RpcListener.listen(gpa, loop, config, backlog) catch |err| {
                for (slots) |*bound| if (bound.listener) |listener| {
                    bound.listener = null;
                    listener.close(null);
                };
                gpa.free(slots);
                self.* = undefined;
                return err;
            };
        }
    }

    /// Start all bound listeners. On a partial failure, stop already-started
    /// servers and close the rest; call `drained` and then `deinit` before
    /// releasing the owner or its dependencies.
    pub fn start(self: *ServerSet, loop: uv.Loop, clock: core.Clock, limits: Server.Limits, connection_limit: ?*Thrift.ConnectionSemaphore) anyerror!void {
        if (self.stopping or self.active_servers != 0) return error.InvalidState;
        for (self.slots, 0..) |*slot, i| {
            const listener = slot.listener orelse return error.InvalidState;
            const dispatch: Thrift.Dispatch = .{ .ctx = &slot.binding, .start = Binding.dispatch };
            slot.server = Server.serve(self.gpa, loop, clock, limits, listener, dispatch, connection_limit) catch |err| {
                self.stop();
                return err;
            };
            self.active_servers += 1;
            slot.binding.index = i;
        }
    }

    /// Stop accepting and drain open RPCs. It is safe to call more than once.
    pub fn stop(self: *ServerSet) void {
        if (self.stopping) return;
        self.stopping = true;
        for (self.slots) |*slot| {
            if (slot.server) |server| {
                server.stop(Binding.onStopped);
            } else if (slot.listener) |listener| {
                slot.listener = null;
                listener.close(null);
            }
        }
    }

    /// Cancel active RPC connections after the configured drain budget.
    /// Already stopped listeners are left alone.
    pub fn cancel(self: *ServerSet) void {
        self.stopping = true;
        for (self.slots) |*slot| if (slot.server) |server| server.cancel(Binding.onStopped);
    }

    pub fn drained(self: *const ServerSet) bool {
        return self.stopping and self.active_servers == 0;
    }

    /// Call after stop and drained. Listener close callbacks are self-owned
    /// and no longer reference this set.
    pub fn deinit(self: *ServerSet) void {
        std.debug.assert(self.drained());
        const gpa = self.gpa;
        gpa.free(self.slots);
        self.* = undefined;
    }

    fn serverStopped(self: *ServerSet, index: usize, server: *Thrift.Server) void {
        const slot = &self.slots[index];
        std.debug.assert(slot.server == server);
        slot.server = null;
        if (slot.listener) |listener| {
            slot.listener = null;
            listener.close(null);
        }
        std.debug.assert(self.active_servers > 0);
        self.active_servers -= 1;
    }
};
