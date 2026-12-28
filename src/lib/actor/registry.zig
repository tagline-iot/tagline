//! Port of lib/eio_actor/registry.ml: a bounded, typed actor registry
//! (ADR-0004 §12).
//!
//! A `Key(Msg)` pairs a name with a `Witness(Msg)`; `lookup` with a
//! `Key(Msg)` yields a `Ref(Msg)`. Witnesses are compared by identity (a
//! process-unique id), so a key with the right name but another witness
//! finds nothing (OCaml `Type.Id.provably_equal`).
//!
//! A registration lasts as long as the incarnation behind the reference:
//! it is removed when that incarnation terminates, before its `onStop`. For
//! one actor the newest generation always wins. At most `capacity` names.
//! Single thread; operations never yield.

const std = @import("std");
const Allocator = std.mem.Allocator;
const actor_ref = @import("actor_ref.zig");
const log = @import("log.zig");

var next_witness: std.atomic.Value(u64) = .init(1);

/// A type witness for message type `Msg`. Two witnesses created by separate
/// calls are distinct, even for the same type.
pub fn Witness(comptime Msg: type) type {
    return struct {
        id: u64,
        pub const Message = Msg;

        pub fn init() @This() {
            return .{ .id = next_witness.fetchAdd(1, .monotonic) };
        }
    };
}

/// A key naming an actor that accepts `Msg` messages. Plain value; `name`
/// is borrowed (the registry copies it on registration).
pub fn Key(comptime Msg: type) type {
    return struct {
        name: []const u8,
        witness: Witness(Msg),

        pub fn init(name: []const u8, witness: Witness(Msg)) @This() {
            return .{ .name = name, .witness = witness };
        }
    };
}

pub const RegisterError = union(enum) {
    /// Registered to another live actor; carries its id.
    name_taken: []const u8,
    /// Registered with another witness (message type).
    type_mismatch,
    /// The reference is not live, or the same actor is registered under
    /// the name with a newer generation.
    stale,
    registry_full,

    /// `pp_register_error`.
    pub fn format(self: RegisterError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .name_taken => |id| try w.print("name taken by {s}", .{id}),
            .type_mismatch => try w.writeAll("type mismatch"),
            .stale => try w.writeAll("stale reference"),
            .registry_full => try w.writeAll("registry full"),
        }
    }

    pub fn eql(a: RegisterError, b: RegisterError) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return a != .name_taken or std.mem.eql(u8, a.name_taken, b.name_taken);
    }
};

const Entry = struct {
    registry: *Registry,
    name: []u8,
    witness: u64,
    slot: *anyopaque,
    generation: u64,
    actor_id: []const u8,
    hook: actor_ref.Hook = .{ .run = onTerminate },

    /// The incarnation terminated: removes the entry only while it is still
    /// this very entry, so an older generation never removes a newer one.
    fn onTerminate(hook: *actor_ref.Hook) void {
        const e: *Entry = @fieldParentPtr("hook", hook);
        const reg = e.registry;
        if (reg.table.get(e.name)) |current| if (current == e) {
            log.debug("registry_removed", .{ .name = e.name, .id = e.actor_id, .generation = e.generation });
            _ = reg.table.remove(e.name);
            reg.free(e);
        };
    }
};

pub const Registry = struct {
    gpa: Allocator,
    max: usize,
    table: std.StringHashMapUnmanaged(*Entry) = .empty,

    /// `error.InvalidArgument` if `capacity == 0`.
    pub fn init(gpa: Allocator, max_names: usize) error{InvalidArgument}!Registry {
        if (max_names == 0) return error.InvalidArgument;
        return .{ .gpa = gpa, .max = max_names };
    }

    pub fn deinit(self: *Registry) void {
        var it = self.table.valueIterator();
        while (it.next()) |e| {
            e.*.hook.cancel();
            self.free(e.*);
        }
        self.table.deinit(self.gpa);
        self.* = undefined;
    }

    fn free(self: *Registry, e: *Entry) void {
        self.gpa.free(e.name);
        self.gpa.destroy(e);
    }

    pub fn capacity(self: *const Registry) usize {
        return self.max;
    }

    pub fn length(self: *const Registry) usize {
        return self.table.count();
    }

    fn insert(self: *Registry, comptime Msg: type, name: []const u8, witness: u64, r: actor_ref.Ref(Msg)) Allocator.Error!?RegisterError {
        const e = try self.gpa.create(Entry);
        errdefer self.gpa.destroy(e);
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        e.* = .{ .registry = self, .name = owned, .witness = witness, .slot = r.slot, .generation = r.generation, .actor_id = r.id() };
        try self.table.ensureUnusedCapacity(self.gpa, 1);
        if (!r.onTerminate(&e.hook)) {
            self.free(e);
            return .stale;
        }
        self.table.putAssumeCapacity(owned, e);
        return null;
    }

    /// `register t key r`: null on success.
    pub fn register(self: *Registry, comptime Msg: type, key: Key(Msg), r: actor_ref.Ref(Msg)) Allocator.Error!?RegisterError {
        if (!r.isLive()) return .stale;
        const existing = self.table.get(key.name) orelse {
            if (self.table.count() >= self.max) return .registry_full;
            return self.insert(Msg, key.name, key.witness.id, r);
        };
        if (existing.witness != key.witness.id) return .type_mismatch;
        if (!std.mem.eql(u8, existing.actor_id, r.id()) or existing.slot != @as(*anyopaque, r.slot)) return .{ .name_taken = existing.actor_id };
        if (r.generation == existing.generation) return null;
        if (r.generation < existing.generation) return .stale;
        existing.hook.cancel();
        _ = self.table.remove(key.name);
        self.free(existing);
        return self.insert(Msg, key.name, key.witness.id, r);
    }

    /// The reference registered under `key`, if any.
    pub fn lookup(self: *Registry, comptime Msg: type, key: Key(Msg)) ?actor_ref.Ref(Msg) {
        const e = self.table.get(key.name) orelse return null;
        if (e.witness != key.witness.id) return null;
        return .{ .slot = @ptrCast(@alignCast(e.slot)), .generation = e.generation };
    }

    pub fn mem(self: *Registry, comptime Msg: type, key: Key(Msg)) bool {
        return self.lookup(Msg, key) != null;
    }

    /// Removes the registration under `key` (if it has `key`'s witness).
    /// Idempotent.
    pub fn unregister(self: *Registry, comptime Msg: type, key: Key(Msg)) void {
        const e = self.table.get(key.name) orelse return;
        if (e.witness != key.witness.id) return;
        e.hook.cancel();
        _ = self.table.remove(key.name);
        self.free(e);
    }
};

// PORT STATUS
// source: lib/eio_actor/registry.ml
// status: complete
// deviations: `Type.Id` witnesses → process-unique ids in a typed
//   `Witness(Msg)`; `Msg` is passed explicitly to register/lookup; names are
//   copied; register returns `Allocator.Error!?RegisterError` (null = Ok);
//   capacity 0 → error.InvalidArgument; `deinit` added.

// Port of test/eio_actor/registry_test.ml (ADR-0004 §12).
const testing = std.testing;
const L = @import("../actor.zig");
const H = @import("test/harness.zig");
const A = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const Reg = L.Registry;
const IntMsg = union(enum) { add: i64, get: *?i64, crash };
const StrMsg = union(enum) { say: []const u8 };
const IntCtx = A.Actor(IntMsg).Ctx;

var int_w: Reg.Witness(IntMsg) = undefined;
var str_w: Reg.Witness(StrMsg) = undefined;
var other_int_w: Reg.Witness(IntMsg) = undefined;
var witnesses_ready = false;

fn witnesses() void {
    if (witnesses_ready) return;
    int_w = .init();
    str_w = .init();
    other_int_w = .init();
    witnesses_ready = true;
}

const IntActor = struct {
    pub const Msg = IntMsg;
    pub const State = i64;
    /// Probe for `removed before on_stop`.
    reg: ?*Reg.Registry = null,
    probe_name: []const u8 = "",
    seen_in_on_stop: ?bool = null,
    /// Supervised incarnations register themselves from init.
    self_register: ?*Reg.Registry = null,
    reg_results: std.ArrayList(?Reg.RegisterError) = .empty,

    pub fn init(self: *IntActor, ctx: *IntCtx, out: *i64) anyerror!A.Completion {
        if (self.self_register) |reg| {
            try self.reg_results.append(testing.allocator, try reg.register(IntMsg, .init("device/0011", int_w), ctx.selfRef()));
            out.* = @as(i64, @intCast(ctx.generation())) * 100;
        } else out.* = 0;
        return .done;
    }
    pub fn handle(_: *IntActor, n: i64, m: IntMsg) anyerror!B.Transition(i64, void) {
        return switch (m) {
            .add => |k| .{ .@"continue" = n + k },
            .get => |slot| blk: {
                slot.* = n;
                break :blk .{ .@"continue" = n };
            },
            .crash => error.Boom,
        };
    }
    pub fn onStop(self: *IntActor, _: *IntCtx, _: ?i64, _: A.ExitReason) anyerror!void {
        if (self.reg) |reg| self.seen_in_on_stop = reg.mem(IntMsg, .init(self.probe_name, int_w));
    }
};

const StrActor = struct {
    pub const Msg = StrMsg;
    pub const State = void;
    pub fn init(_: *StrActor, _: *A.Actor(StrMsg).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(_: *StrActor, _: void, _: StrMsg) anyerror!B.Transition(void, void) {
        return .{ .@"continue" = {} };
    }
};

fn intActor(loop: *H.Loop, scope: *L.Scope, impl: *IntActor, name: []const u8) !*A.Actor(IntMsg) {
    return A.spawn(IntActor, testing.allocator, &loop.queue, scope, impl, .{ .name = name, .capacity = 8 });
}

fn get(loop: *H.Loop, r: A.Actor(IntMsg).Ref) ?i64 {
    var slot: ?i64 = null;
    r.send(.{ .get = &slot }) catch return null;
    loop.settle();
    return slot;
}

fn intKey(name: []const u8) Reg.Key(IntMsg) {
    return .init(name, int_w);
}

test "actor registry typed lookup" {
    witnesses();
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(testing.allocator, 8);
    defer reg.deinit();
    var ai: IntActor = .{};
    const a = try intActor(&loop, &loop.scope, &ai, "a");
    defer a.destroy();
    var si: StrActor = .{};
    const s = try A.spawn(StrActor, testing.allocator, &loop.queue, &loop.scope, &si, .{ .name = "s", .capacity = 8 });
    defer s.destroy();
    const ka = intKey("entity/a");
    try testing.expectEqualStrings("entity/a", ka.name);
    try testing.expect(reg.lookup(IntMsg, ka) == null);
    try testing.expect(try reg.register(IntMsg, ka, a.ref()) == null);
    const r = reg.lookup(IntMsg, ka).?;
    try testing.expect(r.eql(a.ref()));
    try r.send(.{ .add = 41 });
    try testing.expectEqual(@as(?i64, 41), get(&loop, r));
    try testing.expect(reg.mem(IntMsg, ka));
    try testing.expect(try reg.register(IntMsg, ka, a.ref()) == null);
    try testing.expectEqual(@as(usize, 1), reg.length());
    const ka_str: Reg.Key(StrMsg) = .init("entity/a", str_w);
    const ka_other: Reg.Key(IntMsg) = .init("entity/a", other_int_w);
    try testing.expect(reg.lookup(StrMsg, ka_str) == null);
    try testing.expect(reg.lookup(IntMsg, ka_other) == null);
    try testing.expect((try reg.register(StrMsg, ka_str, s.ref())).? == .type_mismatch);
    const ks: Reg.Key(StrMsg) = .init("entity/s", str_w);
    try testing.expect(try reg.register(StrMsg, ks, s.ref()) == null);
    try reg.lookup(StrMsg, ks).?.send(.{ .say = "hi" });
    reg.unregister(StrMsg, ks);
    var bi: IntActor = .{};
    const b = try intActor(&loop, &loop.scope, &bi, "b");
    defer b.destroy();
    try testing.expectEqualStrings(a.id, (try reg.register(IntMsg, ka, b.ref())).?.name_taken);
    reg.unregister(StrMsg, ka_str);
    try testing.expect(reg.mem(IntMsg, ka));
    reg.unregister(IntMsg, ka);
    try testing.expect(reg.lookup(IntMsg, ka) == null and reg.length() == 0);
    reg.unregister(IntMsg, ka);
    try testing.expect(try reg.register(IntMsg, ka, b.ref()) == null);
    // Unregistering cancelled a's hook: stopping a keeps b's entry.
    a.stop(null);
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, ka).?.eql(b.ref()));
    b.stop(null);
    s.stop(null);
    loop.settle();
}

test "actor registry removal on termination" {
    witnesses();
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(testing.allocator, 8);
    defer reg.deinit();
    var ai: IntActor = .{ .reg = &reg, .probe_name = "stopping" };
    const a = try intActor(&loop, &loop.scope, &ai, "stopping");
    defer a.destroy();
    var fi: IntActor = .{};
    const f = try intActor(&loop, &loop.scope, &fi, "failing");
    defer f.destroy();
    var ci: IntActor = .{};
    const c = try intActor(&loop, &loop.scope, &ci, "cancelled");
    defer c.destroy();
    _ = try reg.register(IntMsg, intKey("stopping"), a.ref());
    _ = try reg.register(IntMsg, intKey("failing"), f.ref());
    _ = try reg.register(IntMsg, intKey("failing-alias"), f.ref());
    try testing.expectEqual(@as(usize, 3), reg.length());
    a.stop(null);
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, intKey("stopping")) == null);
    try testing.expectEqual(@as(?bool, false), ai.seen_in_on_stop);
    f.ref().send(.crash) catch {};
    loop.settle();
    try testing.expectEqual(error.Boom, f.exitReason().?.crashed);
    try testing.expect(reg.lookup(IntMsg, intKey("failing")) == null and reg.lookup(IntMsg, intKey("failing-alias")) == null and reg.length() == 0);
    try testing.expect((try reg.register(IntMsg, intKey("stopping"), a.ref())).? == .stale);
    // Cancellation of the actor's scope also removes it.
    var inner = L.Scope.init(&loop.queue);
    try inner.attachTo(&loop.scope);
    defer inner.detachFromParent();
    var c2i: IntActor = .{};
    const c2 = try intActor(&loop, &inner, &c2i, "cancelled-2");
    defer c2.destroy();
    try testing.expect(try reg.register(IntMsg, intKey("cancelled-2"), c2.ref()) == null);
    inner.fail(error.Exit);
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, intKey("cancelled-2")) == null);
    try testing.expectEqual(@as(usize, 0), reg.length());
    c.stop(null);
    loop.settle();
}

fn half(_: *anyopaque) f64 {
    return 0.5;
}
var dummy: u8 = 0;

test "actor registry generations" {
    witnesses();
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(testing.allocator, 8);
    defer reg.deinit();
    const k = intKey("device/0011");
    const sup = try S.Supervisor.create(testing.allocator, &loop.queue, &loop.scope, loop.clock(), .{ .random = .{ .context = &dummy, .call = half } });
    defer sup.destroy();
    var config = S.default_config;
    config.restart = .permanent;
    config.strategy = .restart;
    config.backoff.jitter = 0;
    var impl: IntActor = .{ .self_register = &reg };
    defer impl.reg_results.deinit(testing.allocator);
    const child = try sup.startChild(IntActor, &impl, config, .{ .name = "device", .capacity = 8 });
    loop.settle();
    const r1 = child.ref();
    try testing.expect(reg.lookup(IntMsg, k).?.eql(r1));
    r1.send(.crash) catch {};
    loop.settle();
    try testing.expect(child.lifecycle() == .restarting);
    try testing.expect(reg.lookup(IntMsg, k) == null);
    try testing.expect(loop.tryAdvance());
    try testing.expectEqual(@as(u64, 2), child.generation());
    const r2 = child.ref();
    const looked = reg.lookup(IntMsg, k).?;
    try testing.expect(looked.generation == 2 and looked.eql(r2));
    try testing.expectEqual(@as(?i64, 200), get(&loop, looked));
    try testing.expectEqual(@as(usize, 2), impl.reg_results.items.len);
    for (impl.reg_results.items) |res| try testing.expect(res == null);
    try testing.expect((try reg.register(IntMsg, k, r1)).? == .stale);
    try testing.expect(reg.lookup(IntMsg, k).?.eql(r2));
    try testing.expect((try reg.register(IntMsg, intKey("device/alias"), r1)).? == .stale);
    r2.send(.crash) catch {};
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, k) == null);
    try testing.expect(loop.tryAdvance());
    try testing.expectEqual(@as(u64, 3), reg.lookup(IntMsg, k).?.generation);
    sup.stop();
    loop.settle();
    try testing.expect(sup.outcome() != null);
    try testing.expectEqual(@as(usize, 0), reg.length());
}

test "actor registry bound" {
    witnesses();
    try testing.expectError(error.InvalidArgument, Reg.Registry.init(testing.allocator, 0));
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(testing.allocator, 2);
    defer reg.deinit();
    try testing.expectEqual(@as(usize, 2), reg.capacity());
    var impls: [3]IntActor = @splat(.{});
    const a = try intActor(&loop, &loop.scope, &impls[0], "a");
    defer a.destroy();
    const b = try intActor(&loop, &loop.scope, &impls[1], "b");
    defer b.destroy();
    const c = try intActor(&loop, &loop.scope, &impls[2], "c");
    defer c.destroy();
    try testing.expect(try reg.register(IntMsg, intKey("a"), a.ref()) == null);
    try testing.expect(try reg.register(IntMsg, intKey("b"), b.ref()) == null);
    try testing.expect((try reg.register(IntMsg, intKey("c"), c.ref())).? == .registry_full);
    try testing.expect(try reg.register(IntMsg, intKey("a"), a.ref()) == null);
    try testing.expectEqual(@as(usize, 2), reg.length());
    a.stop(null);
    loop.settle();
    try testing.expect(try reg.register(IntMsg, intKey("c"), c.ref()) == null);
    try testing.expectEqual(@as(usize, 2), reg.length());
    b.stop(null);
    c.stop(null);
    loop.settle();
}
