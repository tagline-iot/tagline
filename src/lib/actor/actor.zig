const std = @import("std");
const zeromq_mod = @import("../zeromq.zig");

pub const max_message_size = 1024 * 1024;
pub const max_identifier_size = 256;
pub const default_mailbox_capacity = 64;
pub const max_actor_limit = 65536;
const zmq_sndhwm = 23;
const zmq_rcvhwm = 24;
const zmq_dontwait = 1;
const stop_kind = "$actor.stop";
var next_generation = std.atomic.Value(u64).init(1);

/// A message is copied into the actor transport before `send` returns.
/// Slices passed to a behavior are owned by the runtime until that callback
/// returns and must not be retained by the behavior.
pub const Message = struct {
    version: u8 = 1,
    message_id: []const u8,
    correlation_id: []const u8 = "",
    tenant_id: []const u8,
    kind: []const u8,
    payload: []const u8 = "",
};

const StartupFailurePoint = enum {
    actor_allocation,
    endpoint_allocation,
    tenant_allocation,
    actor_key_allocation,
    pull_socket,
    pull_option,
    bind,
    thread,
    registry_append,
};
pub const SystemConfig = struct {
    mailbox_capacity: usize = default_mailbox_capacity,
    max_actors: usize = 256,
};

const ResourceCounts = struct {
    actors: usize = 0,
    endpoints: usize = 0,
    tenant_ids: usize = 0,
    actor_keys: usize = 0,
    pull_sockets: usize = 0,
    push_sockets: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    threads: usize = 0,
    registry_entries: usize = 0,
    contexts: usize = 0,
};
pub const Pid = struct {
    system: *System,
    generation: u64,
    id: usize,
    tenant_id: []const u8,
    actor_key: []const u8,
    pub fn send(self: Pid, message: Message) !void {
        return self.system.send(self, message);
    }
    pub fn stop(self: Pid) !void {
        return self.system.stop(self);
    }
};
pub const Behavior = *const fn (context: ?*anyopaque, message: Message) anyerror!void;
pub const FailureHook = *const fn (context: ?*anyopaque, pid: Pid, message: Message, failure: anyerror) void;
/// Reloads application-owned committed state after a behavior failure. The
/// shell does not persist or replace actor state; it reports a reload request
/// and continues only after this bounded callback returns. A reload error is
/// deliberately observed by the restart hook policy below, with no automatic
/// retry loop.
pub const ReloadHook = *const fn (context: ?*anyopaque, pid: Pid, message: Message) anyerror!void;
pub const RestartHook = *const fn (context: ?*anyopaque, pid: Pid, message: Message) void;
pub const Hooks = struct {
    context: ?*anyopaque = null,
    on_failure: ?FailureHook = null,
    on_reload: ?ReloadHook = null,
    on_restart: ?RestartHook = null,
};

const Actor = struct {
    allocator: std.mem.Allocator,
    behavior: Behavior,
    context: ?*anyopaque,
    hooks: Hooks,
    socket: zeromq_mod.Socket,
    endpoint: [:0]u8,
    id: usize,
    tenant_id: []u8,
    actor_key: []u8,
    resources: *ResourceCounts,
    thread: ?std.Thread = null,
    in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn pid(self: *Actor, system: *System) Pid {
        return .{ .system = system, .generation = system.generation, .id = self.id, .tenant_id = self.tenant_id, .actor_key = self.actor_key };
    }
    fn run(self: *Actor, system: *System) void {
        // Socket.recv reserves a full buffer as the truncation sentinel, so
        // keep one byte beyond the largest frame accepted by encode.
        var buffer: [max_message_size + 1]u8 = undefined;
        while (true) {
            const bytes = self.socket.recv(&buffer) catch |err| {
                if (err == error.MessageTooLarge) releaseAdmission(self);
                break;
            };
            var message = decode(self.allocator, bytes) catch {
                releaseAdmission(self);
                continue;
            };
            defer freeMessage(self.allocator, &message);
            if (std.mem.eql(u8, message.kind, stop_kind)) break;
            defer releaseAdmission(self);
            self.behavior(self.context, message) catch |failure| {
                const actor_pid = self.pid(system);
                if (self.hooks.on_failure) |hook| hook(self.hooks.context, actor_pid, message, failure);
                if (self.hooks.on_reload) |hook| _ = hook(self.hooks.context, actor_pid, message) catch {};
                if (self.hooks.on_restart) |hook| hook(self.hooks.context, actor_pid, message);
            };
        }
        self.stopped.store(true, .release);
    }
    fn join(self: *Actor) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
            self.resources.threads -= 1;
        }
    }
    fn deinit(self: *Actor) void {
        self.join();
        self.socket.close();
        self.resources.pull_sockets -= 1;
        self.allocator.free(self.endpoint);
        self.resources.endpoints -= 1;
        self.allocator.free(self.tenant_id);
        self.resources.tenant_ids -= 1;
        self.allocator.free(self.actor_key);
        self.resources.actor_keys -= 1;
        self.resources.actors -= 1;
    }
};

/// Bounded ZeroMQ-backed actor mailboxes. Every actor owns its PULL socket;
/// each sending thread creates and owns its own PUSH socket for one operation.
/// Admission is checked before transport, so ordinary sends never wait for a
/// worker.
pub const System = struct {
    allocator: std.mem.Allocator,
    context: zeromq_mod.Context,
    config: SystemConfig,
    actors: std.ArrayList(*Actor) = .empty,
    generation: u64,
    next_id: usize = 1,
    resources: ResourceCounts = .{},
    stopped: bool = false,

    pub fn init(allocator: std.mem.Allocator) !System {
        return initWithConfig(allocator, .{});
    }
    pub fn initWithConfig(allocator: std.mem.Allocator, config: SystemConfig) !System {
        if (config.mailbox_capacity < 2 or config.mailbox_capacity > std.math.maxInt(c_int)) return error.InvalidMailboxCapacity;
        if (config.max_actors == 0 or config.max_actors > max_actor_limit) return error.InvalidActorLimit;
        const context = try zeromq_mod.Context.init();
        return .{ .allocator = allocator, .context = context, .config = config, .generation = next_generation.fetchAdd(1, .monotonic), .resources = .{ .contexts = 1 } };
    }
    pub fn deinit(self: *System) void {
        if (self.stopped) return;
        self.stopAll();
        for (self.actors.items) |actor| {
            self.resources.registry_entries -= 1;
            actor.deinit();
            self.allocator.destroy(actor);
        }
        self.actors.deinit(self.allocator);
        self.context.deinit();
        self.resources.contexts -= 1;
        self.stopped = true;
    }
    pub fn spawn(self: *System, behavior: Behavior, context: ?*anyopaque) !Pid {
        return self.spawnForTenant("default", "default", behavior, context, .{});
    }
    /// Creates an actor in a tenant-scoped namespace. `actor_key` is opaque
    /// to this layer but is part of the identity, preventing cross-tenant
    /// delivery when resource identifiers collide.
    pub fn spawnForTenant(self: *System, tenant_id: []const u8, actor_key: []const u8, behavior: Behavior, context: ?*anyopaque, hooks: Hooks) !Pid {
        return self.spawnForTenantWithFailure(tenant_id, actor_key, behavior, context, hooks, null);
    }
    fn spawnForTenantWithFailure(self: *System, tenant_id: []const u8, actor_key: []const u8, behavior: Behavior, context: ?*anyopaque, hooks: Hooks, failure: ?StartupFailurePoint) !Pid {
        if (self.stopped) return error.ActorSystemStopped;
        if (self.actors.items.len >= self.config.max_actors) return error.ActorLimitReached;
        try validateIdentifier(tenant_id, error.InvalidTenantId);
        try validateIdentifier(actor_key, error.InvalidActorKey);
        try injectStartupFailure(failure, .actor_allocation);
        const actor = try self.allocator.create(Actor);
        self.resources.actors += 1;
        var actor_owned = true;
        defer if (actor_owned) {
            self.allocator.destroy(actor);
            self.resources.actors -= 1;
        };
        const id = self.next_id;
        self.next_id += 1;
        try injectStartupFailure(failure, .endpoint_allocation);
        const endpoint = try std.fmt.allocPrintSentinel(self.allocator, "inproc://tagline-actor-{d}", .{id}, 0);
        self.resources.endpoints += 1;
        var endpoint_owned = true;
        defer if (endpoint_owned) {
            self.allocator.free(endpoint);
            self.resources.endpoints -= 1;
        };
        try injectStartupFailure(failure, .tenant_allocation);
        const owned_tenant = try self.allocator.dupe(u8, tenant_id);
        self.resources.tenant_ids += 1;
        var tenant_owned = true;
        defer if (tenant_owned) {
            self.allocator.free(owned_tenant);
            self.resources.tenant_ids -= 1;
        };
        try injectStartupFailure(failure, .actor_key_allocation);
        const owned_key = try self.allocator.dupe(u8, actor_key);
        self.resources.actor_keys += 1;
        var key_owned = true;
        defer if (key_owned) {
            self.allocator.free(owned_key);
            self.resources.actor_keys -= 1;
        };
        try injectStartupFailure(failure, .pull_socket);
        var socket = try self.context.socket(.pull);
        self.resources.pull_sockets += 1;
        var socket_owned = true;
        defer if (socket_owned) {
            socket.close();
            self.resources.pull_sockets -= 1;
        };
        try injectStartupFailure(failure, .pull_option);
        try socket.setInt(zmq_rcvhwm, @intCast(self.config.mailbox_capacity));
        try injectStartupFailure(failure, .bind);
        try socket.bind(endpoint);
        actor.* = .{ .allocator = self.allocator, .behavior = behavior, .context = context, .hooks = hooks, .socket = socket, .endpoint = endpoint, .id = id, .tenant_id = owned_tenant, .actor_key = owned_key, .resources = &self.resources };
        endpoint_owned = false;
        tenant_owned = false;
        key_owned = false;
        socket_owned = false;
        injectStartupFailure(failure, .thread) catch |err| {
            self.cleanupUnregisteredActor(actor);
            actor_owned = false;
            return err;
        };
        actor.thread = std.Thread.spawn(.{}, Actor.run, .{ actor, self }) catch |err| {
            self.cleanupUnregisteredActor(actor);
            actor_owned = false;
            return err;
        };
        self.resources.threads += 1;
        if (failure == .registry_append) {
            self.cleanupUnregisteredActor(actor);
            actor_owned = false;
            return error.InjectedStartupFailure;
        }
        self.actors.append(self.allocator, actor) catch |err| {
            self.cleanupUnregisteredActor(actor);
            actor_owned = false;
            return err;
        };
        self.resources.registry_entries += 1;
        actor_owned = false;
        return .{ .system = self, .generation = self.generation, .id = id, .tenant_id = actor.tenant_id, .actor_key = actor.actor_key };
    }
    fn cleanupUnregisteredActor(self: *System, actor: *Actor) void {
        var encoded: [max_message_size]u8 = undefined;
        const bytes = encode(.{ .message_id = "system-stop", .tenant_id = actor.tenant_id, .kind = stop_kind }, &encoded) catch unreachable;
        self.sendToActor(actor, bytes, 0) catch {};
        actor.deinit();
        self.allocator.destroy(actor);
    }
    fn sendToActor(self: *System, actor: *Actor, bytes: []const u8, flags: c_int) !void {
        var sender = try self.context.socket(.push);
        _ = self.resources.push_sockets.fetchAdd(1, .monotonic);
        defer {
            sender.close();
            _ = self.resources.push_sockets.fetchSub(1, .monotonic);
        }
        try sender.setInt(zmq_sndhwm, @intCast(self.config.mailbox_capacity));
        try sender.connect(actor.endpoint);
        try sender.sendFlags(bytes, flags);
    }
    pub fn send(self: *System, pid: Pid, message: Message) !void {
        if (self.stopped) return error.ActorSystemStopped;
        try validate(message);
        const actor = self.find(pid) orelse return error.UnknownPid;
        if (!std.mem.eql(u8, pid.tenant_id, message.tenant_id) or !std.mem.eql(u8, actor.tenant_id, message.tenant_id)) return error.TenantMismatch;
        if (!std.mem.eql(u8, pid.actor_key, actor.actor_key)) return error.ActorKeyMismatch;
        if (std.mem.eql(u8, message.kind, stop_kind)) return error.InvalidMessageKind;
        if (!reserve(actor, self.config.mailbox_capacity)) return error.AdmissionFull;
        errdefer releaseAdmission(actor);
        var encoded: [max_message_size]u8 = undefined;
        const bytes = try encode(message, &encoded);
        self.sendToActor(actor, bytes, zmq_dontwait) catch return error.AdmissionFull;
    }
    pub fn stop(self: *System, pid: Pid) !void {
        if (self.stopped) return error.ActorSystemStopped;
        const actor = self.find(pid) orelse return error.UnknownPid;
        if (actor.stopped.load(.acquire)) return;
        var encoded: [max_message_size]u8 = undefined;
        const bytes = try encode(.{ .message_id = "system-stop", .tenant_id = actor.tenant_id, .kind = stop_kind }, &encoded);
        self.sendToActor(actor, bytes, 0) catch return error.StopFailed;
        actor.join();
    }
    pub fn stopAll(self: *System) void {
        for (self.actors.items) |actor| self.stop(self.pidFor(actor)) catch {};
    }
    fn pidFor(self: *System, actor: *Actor) Pid {
        return .{ .system = self, .generation = self.generation, .id = self.indexOf(actor), .tenant_id = actor.tenant_id, .actor_key = actor.actor_key };
    }
    fn find(self: *System, pid: Pid) ?*Actor {
        if (pid.system != self or pid.generation != self.generation) return null;
        for (self.actors.items) |actor| if (self.indexOf(actor) == pid.id) return actor;
        return null;
    }
    fn indexOf(self: *System, actor: *Actor) usize {
        for (self.actors.items, 0..) |candidate, index| if (candidate == actor) return index + 1;
        return 0;
    }
};

fn injectStartupFailure(failure: ?StartupFailurePoint, point: StartupFailurePoint) !void {
    if (failure == point) return error.InjectedStartupFailure;
}

fn reserve(actor: *Actor, capacity: usize) bool {
    while (true) {
        const current = actor.in_flight.load(.acquire);
        if (current >= capacity - 1) return false;
        if (actor.in_flight.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) == null) return true;
    }
}
fn releaseAdmission(actor: *Actor) void {
    while (true) {
        const current = actor.in_flight.load(.acquire);
        if (current == 0) return;
        if (actor.in_flight.cmpxchgWeak(current, current - 1, .acq_rel, .acquire) == null) return;
    }
}
fn validateIdentifier(value: []const u8, comptime invalid: anyerror) !void {
    if (value.len == 0 or value.len > max_identifier_size) return invalid;
}
fn validate(message: Message) !void {
    if (message.version != 1) return error.UnsupportedVersion;
    try validateIdentifier(message.message_id, error.InvalidMessageId);
    try validateIdentifier(message.tenant_id, error.InvalidTenantId);
    try validateIdentifier(message.kind, error.InvalidMessageKind);
    if (message.correlation_id.len > max_identifier_size) return error.InvalidCorrelationId;
    if (message.payload.len > max_message_size) return error.MessageTooLarge;
}
fn encode(message: Message, buffer: []u8) ![]const u8 {
    var offset: usize = 0;
    buffer[offset] = message.version;
    offset += 1;
    for ([_][]const u8{ message.message_id, message.correlation_id, message.tenant_id, message.kind, message.payload }) |part| {
        if (part.len > std.math.maxInt(u32) or offset + 4 + part.len > buffer.len) return error.MessageTooLarge;
        std.mem.writeInt(u32, @ptrCast(buffer[offset..].ptr), @intCast(part.len), .little);
        offset += 4;
        @memcpy(buffer[offset .. offset + part.len], part);
        offset += part.len;
    }
    return buffer[0..offset];
}
fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Message {
    if (bytes.len == 0) return error.InvalidMessage;
    const version = bytes[0];
    var offset: usize = 1;
    var parts: [5][]u8 = undefined;
    var initialized: usize = 0;
    errdefer for (parts[0..initialized]) |part| allocator.free(part);
    for (&parts) |*part| {
        if (offset > bytes.len or bytes.len - offset < 4) return error.InvalidMessage;
        const length = std.mem.readInt(u32, @ptrCast(bytes[offset..].ptr), .little);
        offset += 4;
        if (offset > bytes.len or length > bytes.len - offset) return error.InvalidMessage;
        part.* = try allocator.dupe(u8, bytes[offset .. offset + length]);
        initialized += 1;
        offset += length;
    }
    if (offset != bytes.len) return error.InvalidMessage;
    const message = Message{ .version = version, .message_id = parts[0], .correlation_id = parts[1], .tenant_id = parts[2], .kind = parts[3], .payload = parts[4] };
    validate(message) catch |err| {
        freeMessage(allocator, &message);
        initialized = 0;
        return err;
    };
    return message;
}
fn freeMessage(allocator: std.mem.Allocator, message: *const Message) void {
    allocator.free(message.message_id);
    allocator.free(message.correlation_id);
    allocator.free(message.tenant_id);
    allocator.free(message.kind);
    allocator.free(message.payload);
}

test "zeroMQ actors receive copied tenant-aware messages and stop" {
    const State = struct { received: std.atomic.Value(usize) = std.atomic.Value(usize).init(0), tenant: []const u8 = "" };
    const noop = struct {
        fn handle(context: ?*anyopaque, message: Message) !void {
            const state: *State = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, message.tenant_id, state.tenant) and std.mem.eql(u8, message.kind, "uplink.accept") and std.mem.eql(u8, message.payload, "payload")) _ = state.received.fetchAdd(1, .monotonic);
        }
    }.handle;
    var state = State{ .tenant = "tenant-a" };
    var system = try System.init(std.testing.allocator);
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "device-1", noop, &state, .{});
    var payload = [_]u8{ 'p', 'a', 'y', 'l', 'o', 'a', 'd' };
    try pid.send(.{ .message_id = "m-1", .tenant_id = "tenant-a", .kind = "uplink.accept", .payload = &payload });
    @memset(&payload, 'x');
    try pid.stop();
    try std.testing.expectEqual(@as(usize, 1), state.received.load(.monotonic));
}
test "actor admission, tenant mismatch, and failure restart hooks are bounded" {
    const Counters = struct { failures: std.atomic.Value(usize) = std.atomic.Value(usize).init(0), restarts: std.atomic.Value(usize) = std.atomic.Value(usize).init(0) };
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {
            return error.Poison;
        }
    }.run;
    const failure = struct {
        fn run(context: ?*anyopaque, _: Pid, _: Message, _: anyerror) void {
            const c: *Counters = @ptrCast(@alignCast(context.?));
            _ = c.failures.fetchAdd(1, .monotonic);
        }
    }.run;
    const restart = struct {
        fn run(context: ?*anyopaque, _: Pid, _: Message) void {
            const c: *Counters = @ptrCast(@alignCast(context.?));
            _ = c.restarts.fetchAdd(1, .monotonic);
        }
    }.run;
    var counters = Counters{};
    var system = try System.initWithConfig(std.testing.allocator, .{ .mailbox_capacity = 2, .max_actors = 1 });
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "same-resource", behavior, null, .{ .context = &counters, .on_failure = failure, .on_restart = restart });
    try std.testing.expectError(error.TenantMismatch, pid.send(.{ .message_id = "m", .tenant_id = "tenant-b", .kind = "work" }));
    try pid.send(.{ .message_id = "m-1", .tenant_id = "tenant-a", .kind = "work" });
    // on_restart runs after on_failure on the actor thread; wait for the last hook.
    while (counters.restarts.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(usize, 1), counters.failures.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), counters.restarts.load(.monotonic));
    try pid.stop();
}

test "actor failure requests committed-state reload with stable identity" {
    const State = struct {
        reloads: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        identity_ok: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        message_id_ok: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {
            return error.Poison;
        }
    }.run;
    const reload = struct {
        fn run(context: ?*anyopaque, pid: Pid, message: Message) !void {
            const state: *State = @ptrCast(@alignCast(context.?));
            state.identity_ok.store(std.mem.eql(u8, pid.tenant_id, "tenant-a") and std.mem.eql(u8, pid.actor_key, "actor-1"), .release);
            state.message_id_ok.store(std.mem.eql(u8, message.message_id, "committed-event-7") and std.mem.eql(u8, message.tenant_id, "tenant-a"), .release);
            _ = state.reloads.fetchAdd(1, .release);
        }
    }.run;
    var state = State{};
    var system = try System.init(std.testing.allocator);
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "actor-1", behavior, null, .{ .context = &state, .on_reload = reload });
    try pid.send(.{ .message_id = "committed-event-7", .tenant_id = "tenant-a", .kind = "work" });
    while (state.reloads.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expect(state.identity_ok.load(.acquire));
    try std.testing.expect(state.message_id_ok.load(.acquire));
    try pid.stop();
}

test "ordinary admission reserves capacity for shutdown" {
    const Gate = struct {
        entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };
    const blocking = struct {
        fn run(context: ?*anyopaque, _: Message) !void {
            const gate: *Gate = @ptrCast(@alignCast(context.?));
            gate.entered.store(true, .release);
            while (!gate.release.load(.acquire)) std.Thread.yield() catch {};
        }
    }.run;
    var gate = Gate{};
    var system = try System.initWithConfig(std.testing.allocator, .{ .mailbox_capacity = 2 });
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "blocked", blocking, &gate, .{});
    try pid.send(.{ .message_id = "m-1", .tenant_id = "tenant-a", .kind = "work" });
    while (!gate.entered.load(.acquire)) std.Thread.yield() catch {};
    try std.testing.expectError(error.AdmissionFull, pid.send(.{ .message_id = "m-2", .tenant_id = "tenant-a", .kind = "work" }));
    gate.release.store(true, .release);
    try pid.stop();
    system.deinit();
}

test "tenant-scoped actor identities remain distinct" {
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {}
    }.run;
    var system = try System.init(std.testing.allocator);
    defer system.deinit();
    const first = try system.spawnForTenant("tenant-a", "device-1", behavior, null, .{});
    const second = try system.spawnForTenant("tenant-b", "device-1", behavior, null, .{});
    try std.testing.expect(!std.mem.eql(u8, first.tenant_id, second.tenant_id));
    try std.testing.expect(first.id != second.id);
    try first.stop();
    try second.stop();
}

test "normal stop releases worker ownership before system deinit" {
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {}
    }.run;
    var system = try System.init(std.testing.allocator);
    const pid = try system.spawnForTenant("tenant-a", "worker", behavior, null, .{});
    try std.testing.expectEqual(@as(usize, 1), system.resources.threads);

    try pid.stop();
    try std.testing.expectEqual(@as(usize, 0), system.resources.threads);

    system.deinit();
    try std.testing.expectEqual(@as(usize, 0), system.resources.actors);
    try std.testing.expectEqual(@as(usize, 0), system.resources.pull_sockets);
    try std.testing.expectEqual(@as(usize, 0), system.resources.push_sockets.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), system.resources.registry_entries);
    try std.testing.expectEqual(@as(usize, 0), system.resources.contexts);
}

test "concurrent senders use owned push sockets and clean them up" {
    const State = struct {
        system: *System,
        pid: Pid,
        unexpected: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    };
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {}
    }.run;
    const worker = struct {
        fn run(state: *State, index: usize) void {
            var message_id: [32]u8 = undefined;
            for (0..4) |attempt| {
                const message_id_slice = std.fmt.bufPrint(&message_id, "sender-{d}-{d}", .{ index, attempt }) catch unreachable;
                state.system.send(state.pid, .{ .message_id = message_id_slice, .tenant_id = "tenant-a", .kind = "work" }) catch |err| {
                    if (err != error.AdmissionFull) _ = state.unexpected.fetchAdd(1, .monotonic);
                };
            }
        }
    }.run;

    var system = try System.initWithConfig(std.testing.allocator, .{ .mailbox_capacity = 64 });
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "concurrent", behavior, null, .{});
    var state = State{ .system = &system, .pid = pid };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, worker, .{ &state, index });
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(usize, 0), state.unexpected.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), system.resources.push_sockets.load(.monotonic));
    try pid.stop();
}

test "maximum accepted frame is delivered and releases admission" {
    const State = struct {
        received: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        active: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    };
    const behavior = struct {
        fn run(context: ?*anyopaque, _: Message) !void {
            const state: *State = @ptrCast(@alignCast(context.?));
            _ = state.active.fetchAdd(1, .acq_rel);
            defer _ = state.active.fetchSub(1, .acq_rel);
            _ = state.received.fetchAdd(1, .monotonic);
        }
    }.run;

    var state = State{};
    var system = try System.initWithConfig(std.testing.allocator, .{ .mailbox_capacity = 2 });
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "maximum", behavior, &state, .{});

    const fixed_fields = 1 + (5 * @sizeOf(u32)) + "m".len + "tenant-a".len + "k".len;
    const payload_size = max_message_size - fixed_fields;
    const payload = try std.testing.allocator.alloc(u8, payload_size);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');

    try pid.send(.{ .message_id = "m", .tenant_id = "tenant-a", .kind = "k", .payload = payload });
    while (state.received.load(.acquire) == 0) std.Thread.yield() catch {};
    while (state.active.load(.acquire) != 0) std.Thread.yield() catch {};
    // The behavior's completion and the runtime's admission release are two
    // separate atomic updates.  Wait for the public send operation to observe
    // the release instead of assuming that callback completion makes the
    // release visible in the same instant.
    while (true) {
        pid.send(.{ .message_id = "m-2", .tenant_id = "tenant-a", .kind = "k" }) catch |err| switch (err) {
            error.AdmissionFull => {
                std.Thread.yield() catch {};
                continue;
            },
            else => return err,
        };
        break;
    }
    try pid.stop();
    try std.testing.expectEqual(@as(usize, 2), state.received.load(.monotonic));
}

test "system reconstruction rejects stale pid generation" {
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {}
    }.run;

    var system = try System.init(std.testing.allocator);
    const stale = try system.spawnForTenant("tenant-a", "resource", behavior, null, .{});
    system.deinit();

    system = try System.init(std.testing.allocator);
    defer system.deinit();
    const replacement = try system.spawnForTenant("tenant-a", "resource", behavior, null, .{});
    try std.testing.expectError(error.UnknownPid, stale.send(.{ .message_id = "stale", .tenant_id = "tenant-a", .kind = "work" }));
    try replacement.stop();
}

test "malformed fully allocated envelope is freed exactly once" {
    var encoded: [128]u8 = undefined;
    const bytes = try encode(.{ .version = 2, .message_id = "message", .correlation_id = "correlation", .tenant_id = "tenant-a", .kind = "work", .payload = "payload" }, &encoded);
    try std.testing.expectError(error.UnsupportedVersion, decode(std.testing.allocator, bytes));
}

test "invalid envelopes and limits are rejected before behavior admission" {
    const State = struct { calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0) };
    const behavior = struct {
        fn run(context: ?*anyopaque, _: Message) !void {
            const state: *State = @ptrCast(@alignCast(context.?));
            _ = state.calls.fetchAdd(1, .monotonic);
        }
    }.run;
    var state = State{};
    var system = try System.init(std.testing.allocator);
    defer system.deinit();
    const pid = try system.spawnForTenant("tenant-a", "actor-a", behavior, &state, .{});
    var oversized_identifier: [max_identifier_size + 1]u8 = undefined;
    var oversized_payload: [max_message_size + 1]u8 = undefined;
    const base = Message{ .message_id = "message", .tenant_id = "tenant-a", .kind = "work" };

    try std.testing.expectError(error.UnsupportedVersion, pid.send(.{ .version = 2, .message_id = base.message_id, .tenant_id = base.tenant_id, .kind = base.kind }));
    try std.testing.expectError(error.InvalidMessageId, pid.send(.{ .message_id = "", .tenant_id = base.tenant_id, .kind = base.kind }));
    try std.testing.expectError(error.InvalidMessageId, pid.send(.{ .message_id = &oversized_identifier, .tenant_id = base.tenant_id, .kind = base.kind }));
    try std.testing.expectError(error.InvalidTenantId, pid.send(.{ .message_id = base.message_id, .tenant_id = "", .kind = base.kind }));
    try std.testing.expectError(error.InvalidTenantId, pid.send(.{ .message_id = base.message_id, .tenant_id = &oversized_identifier, .kind = base.kind }));
    try std.testing.expectError(error.InvalidMessageKind, pid.send(.{ .message_id = base.message_id, .tenant_id = base.tenant_id, .kind = "" }));
    try std.testing.expectError(error.InvalidMessageKind, pid.send(.{ .message_id = base.message_id, .tenant_id = base.tenant_id, .kind = &oversized_identifier }));
    try std.testing.expectError(error.InvalidCorrelationId, pid.send(.{ .message_id = base.message_id, .correlation_id = &oversized_identifier, .tenant_id = base.tenant_id, .kind = base.kind }));
    try std.testing.expectError(error.MessageTooLarge, pid.send(.{ .message_id = base.message_id, .tenant_id = base.tenant_id, .kind = base.kind, .payload = &oversized_payload }));
    try std.testing.expectEqual(@as(usize, 0), state.calls.load(.monotonic));
    try pid.stop();
}

test "invalid system limits and actor limit admission are deterministic" {
    try std.testing.expectError(error.InvalidMailboxCapacity, System.initWithConfig(std.testing.allocator, .{ .mailbox_capacity = 1 }));
    try std.testing.expectError(error.InvalidMailboxCapacity, System.initWithConfig(std.testing.allocator, .{ .mailbox_capacity = std.math.maxInt(c_int) + 1 }));
    try std.testing.expectError(error.InvalidActorLimit, System.initWithConfig(std.testing.allocator, .{ .max_actors = 0 }));
    try std.testing.expectError(error.InvalidActorLimit, System.initWithConfig(std.testing.allocator, .{ .max_actors = max_actor_limit + 1 }));

    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {}
    }.run;
    var system = try System.initWithConfig(std.testing.allocator, .{ .max_actors = 1 });
    defer system.deinit();
    const first = try system.spawnForTenant("tenant-a", "first", behavior, null, .{});
    try std.testing.expectError(error.ActorLimitReached, system.spawnForTenant("tenant-a", "second", behavior, null, .{}));
    try first.stop();
}

test "partial actor startup failures release all owned resources" {
    const behavior = struct {
        fn run(_: ?*anyopaque, _: Message) !void {}
    }.run;
    const points = [_]StartupFailurePoint{
        .actor_allocation,
        .endpoint_allocation,
        .tenant_allocation,
        .actor_key_allocation,
        .pull_socket,
        .pull_option,
        .bind,
        .thread,
        .registry_append,
    };
    for (points) |point| {
        var system = try System.init(std.testing.allocator);
        try std.testing.expectError(error.InjectedStartupFailure, system.spawnForTenantWithFailure("tenant-a", "actor-a", behavior, null, .{}, point));
        system.deinit();
        try std.testing.expectEqual(@as(usize, 0), system.resources.actors);
        try std.testing.expectEqual(@as(usize, 0), system.resources.endpoints);
        try std.testing.expectEqual(@as(usize, 0), system.resources.tenant_ids);
        try std.testing.expectEqual(@as(usize, 0), system.resources.actor_keys);
        try std.testing.expectEqual(@as(usize, 0), system.resources.pull_sockets);
        try std.testing.expectEqual(@as(usize, 0), system.resources.push_sockets.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), system.resources.threads);
        try std.testing.expectEqual(@as(usize, 0), system.resources.registry_entries);
        try std.testing.expectEqual(@as(usize, 0), system.resources.contexts);
    }
}
