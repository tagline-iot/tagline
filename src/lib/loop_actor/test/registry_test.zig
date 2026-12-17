//! Port of test/eio_actor/registry_test.ml (ADR-0004 §12).

const std = @import("std");
const testing = std.testing;
const core = @import("../../async/async_core.zig");
const L = @import("../../loop_actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const Reg = L.Registry;
const gpa = testing.allocator;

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
            try self.reg_results.append(gpa, try reg.register(IntMsg, .init("device/0011", int_w), ctx.selfRef()));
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
    return A.spawn(IntActor, gpa, &loop.queue, scope, impl, .{ .name = name, .capacity = 8 });
}

fn get(loop: *H.Loop, r: A.Actor(IntMsg).Ref) ?i64 {
    var slot: ?i64 = null;
    if (r.send(.{ .get = &slot }) != .ok) return null;
    loop.settle();
    return slot;
}

fn key(name: []const u8) Reg.Key(IntMsg) {
    return .init(name, int_w);
}

test "loop_actor registry typed lookup" {
    witnesses();
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(gpa, 8);
    defer reg.deinit();
    var ai: IntActor = .{};
    const a = try intActor(&loop, &loop.scope, &ai, "a");
    defer a.destroy();
    var si: StrActor = .{};
    const s = try A.spawn(StrActor, gpa, &loop.queue, &loop.scope, &si, .{ .name = "s", .capacity = 8 });
    defer s.destroy();
    const ka = key("entity/a");
    try testing.expectEqualStrings("entity/a", ka.name);
    try testing.expect(reg.lookup(IntMsg, ka) == null);
    try testing.expect(try reg.register(IntMsg, ka, a.ref()) == null);
    const r = reg.lookup(IntMsg, ka).?;
    try testing.expect(r.eql(a.ref()));
    try testing.expect(r.send(.{ .add = 41 }) == .ok);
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
    try testing.expect(reg.lookup(StrMsg, ks).?.send(.{ .say = "hi" }) == .ok);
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

test "loop_actor registry removal on termination" {
    witnesses();
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(gpa, 8);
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
    _ = try reg.register(IntMsg, key("stopping"), a.ref());
    _ = try reg.register(IntMsg, key("failing"), f.ref());
    _ = try reg.register(IntMsg, key("failing-alias"), f.ref());
    try testing.expectEqual(@as(usize, 3), reg.length());
    a.stop(null);
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, key("stopping")) == null);
    try testing.expectEqual(@as(?bool, false), ai.seen_in_on_stop);
    _ = f.ref().send(.crash);
    loop.settle();
    try testing.expectEqual(error.Boom, f.exitReason().?.crashed);
    try testing.expect(reg.lookup(IntMsg, key("failing")) == null and reg.lookup(IntMsg, key("failing-alias")) == null and reg.length() == 0);
    try testing.expect((try reg.register(IntMsg, key("stopping"), a.ref())).? == .stale);
    // Cancellation of the actor's scope also removes it.
    var inner = L.Scope.init(&loop.queue);
    try inner.attachTo(&loop.scope);
    defer inner.detachFromParent();
    var c2i: IntActor = .{};
    const c2 = try intActor(&loop, &inner, &c2i, "cancelled-2");
    defer c2.destroy();
    try testing.expect(try reg.register(IntMsg, key("cancelled-2"), c2.ref()) == null);
    inner.fail(error.Exit);
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, key("cancelled-2")) == null);
    try testing.expectEqual(@as(usize, 0), reg.length());
    c.stop(null);
    loop.settle();
}

fn half(_: *anyopaque) f64 {
    return 0.5;
}
var dummy: u8 = 0;

test "loop_actor registry generations" {
    witnesses();
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(gpa, 8);
    defer reg.deinit();
    const k = key("device/0011");
    const sup = try S.Supervisor.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .random = .{ .context = &dummy, .call = half } });
    defer sup.destroy();
    var config = S.default_config;
    config.restart = .permanent;
    config.strategy = .restart;
    config.backoff.jitter = 0;
    var impl: IntActor = .{ .self_register = &reg };
    defer impl.reg_results.deinit(gpa);
    const child = (try sup.startChild(IntActor, &impl, config, .{ .name = "device", .capacity = 8 })).ok;
    loop.settle();
    const r1 = child.ref();
    try testing.expect(reg.lookup(IntMsg, k).?.eql(r1));
    _ = r1.send(.crash);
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
    try testing.expect((try reg.register(IntMsg, key("device/alias"), r1)).? == .stale);
    _ = r2.send(.crash);
    loop.settle();
    try testing.expect(reg.lookup(IntMsg, k) == null);
    try testing.expect(loop.tryAdvance());
    try testing.expectEqual(@as(u64, 3), reg.lookup(IntMsg, k).?.generation);
    sup.stop();
    loop.settle();
    try testing.expect(sup.outcome() != null);
    try testing.expectEqual(@as(usize, 0), reg.length());
}

test "loop_actor registry bound" {
    witnesses();
    try testing.expectError(error.InvalidArgument, Reg.Registry.init(gpa, 0));
    var loop: H.Loop = undefined;
    loop.init();
    var reg = try Reg.Registry.init(gpa, 2);
    defer reg.deinit();
    try testing.expectEqual(@as(usize, 2), reg.capacity());
    var impls: [3]IntActor = @splat(.{});
    const a = try intActor(&loop, &loop.scope, &impls[0], "a");
    defer a.destroy();
    const b = try intActor(&loop, &loop.scope, &impls[1], "b");
    defer b.destroy();
    const c = try intActor(&loop, &loop.scope, &impls[2], "c");
    defer c.destroy();
    try testing.expect(try reg.register(IntMsg, key("a"), a.ref()) == null);
    try testing.expect(try reg.register(IntMsg, key("b"), b.ref()) == null);
    try testing.expect((try reg.register(IntMsg, key("c"), c.ref())).? == .registry_full);
    try testing.expect(try reg.register(IntMsg, key("a"), a.ref()) == null);
    try testing.expectEqual(@as(usize, 2), reg.length());
    a.stop(null);
    loop.settle();
    try testing.expect(try reg.register(IntMsg, key("c"), c.ref()) == null);
    try testing.expectEqual(@as(usize, 2), reg.length());
    b.stop(null);
    c.stop(null);
    loop.settle();
}
