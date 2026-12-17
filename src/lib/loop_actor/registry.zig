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
