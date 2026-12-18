//! Bounded cache of verified API-key principals. Entries contain only the
//! token fingerprint and principal metadata, never the presented credential.
//! OCaml `lib/lns_rpc/key_cache.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const Principal = @import("principal.zig").Principal;
const Scope = @import("scope.zig").Scope;

pub const Entry = struct {
    principal: Principal,
    expires_at_ms: ?i64,
};

const Slot = struct {
    fingerprint: [32]u8,
    entry: Entry,
    inserted_ns: u64,
    active: bool = true,
};

pub const KeyCache = struct {
    allocator: Allocator,
    slots: []Slot,
    ttl_ns: u64,
    generation_value: u64 = 0,
    length_value: usize = 0,

    /// `ttl_seconds` must be finite and positive; capacity must be positive.
    pub fn init(allocator: Allocator, capacity: usize, ttl_seconds: f64) (Allocator.Error || error{InvalidArgument})!KeyCache {
        if (capacity == 0 or !std.math.isFinite(ttl_seconds) or ttl_seconds <= 0) return error.InvalidArgument;
        const ttl_ns_float = ttl_seconds * 1e9;
        if (ttl_ns_float >= 18446744073709551615.0) return error.InvalidArgument;
        const slots = try allocator.alloc(Slot, capacity);
        @memset(slots, .{ .fingerprint = undefined, .entry = undefined, .inserted_ns = 0, .active = false });
        return .{
            .allocator = allocator,
            .slots = slots,
            .ttl_ns = @intFromFloat(ttl_ns_float),
        };
    }

    pub fn deinit(self: *KeyCache) void {
        for (self.slots) |*slot| if (slot.active) self.allocator.free(slot.entry.principal.scopes);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    fn keyLive(entry: Entry, now_ms: i64) bool {
        return if (entry.expires_at_ms) |expires| now_ms < expires else true;
    }

    fn live(self: *const KeyCache, slot: Slot, now_ns: u64, now_ms: i64) bool {
        return slot.active and now_ns -| slot.inserted_ns < self.ttl_ns and keyLive(slot.entry, now_ms);
    }

    fn remove(self: *KeyCache, slot: *Slot) void {
        self.allocator.free(slot.entry.principal.scopes);
        slot.active = false;
        self.length_value -= 1;
    }

    /// Returns a live principal entry and refreshes its LRU position.
    pub fn find(self: *KeyCache, fingerprint: [32]u8, now_ns: u64, now_ms: i64) ?Entry {
        for (self.slots) |*slot| {
            if (!slot.active) continue;
            if (!std.mem.eql(u8, &slot.fingerprint, &fingerprint)) continue;
            if (!self.live(slot.*, now_ns, now_ms)) {
                self.remove(slot);
                return null;
            }
            return slot.entry;
        }
        return null;
    }

    fn copyEntry(self: *KeyCache, entry: Entry) Allocator.Error!Entry {
        return .{ .principal = .{
            .key_id = entry.principal.key_id,
            .tenant = entry.principal.tenant,
            .scopes = try self.allocator.dupe(Scope, entry.principal.scopes),
        }, .expires_at_ms = entry.expires_at_ms };
    }

    /// Inserts unless a revocation changed the generation while verification
    /// was running. At capacity, evicts the least recently used live entry.
    pub fn add(self: *KeyCache, fingerprint: [32]u8, entry: Entry, now_ns: u64, now_ms: i64, generation_snapshot: u64) Allocator.Error!void {
        if (generation_snapshot != self.generation_value) return;
        for (self.slots) |*slot| {
            if (slot.active and std.mem.eql(u8, &slot.fingerprint, &fingerprint)) {
                const copied = try self.copyEntry(entry);
                self.allocator.free(slot.entry.principal.scopes);
                slot.* = .{ .fingerprint = fingerprint, .entry = copied, .inserted_ns = now_ns };
                return;
            }
        }
        var target: ?*Slot = null;
        var oldest: ?*Slot = null;
        for (self.slots) |*slot| {
            if (!slot.active or !self.live(slot.*, now_ns, now_ms)) {
                if (slot.active) self.remove(slot);
                target = slot;
                break;
            }
            if (oldest == null or slot.inserted_ns < oldest.?.inserted_ns) oldest = slot;
        }
        if (target == null) {
            target = oldest.?;
            self.remove(target.?);
        }
        const copied = try self.copyEntry(entry);
        target.?.* = .{ .fingerprint = fingerprint, .entry = copied, .inserted_ns = now_ns };
        self.length_value += 1;
    }

    /// Remove entries for a revoked key and invalidate in-flight verifications.
    pub fn evictKey(self: *KeyCache, id: domain.ResourceId) void {
        for (self.slots) |*slot| {
            if (slot.active and domain.ResourceId.eql(slot.entry.principal.key_id, id)) self.remove(slot);
        }
        self.generation_value +%= 1;
    }

    pub fn generation(self: *const KeyCache) u64 {
        return self.generation_value;
    }

    pub fn len(self: *const KeyCache) usize {
        return self.length_value;
    }
};

// PORT STATUS
// source: lib/lns_rpc/key_cache.ml (+ .mli)
// todos: 0    confidence: medium
// note: bounded LRU slots replace Hashtbl; fingerprints are fixed-size SHA-256 values
