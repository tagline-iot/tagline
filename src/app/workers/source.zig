//! The source boundary of a worker (ADR-0008). A source is owned by one
//! runner thread and uses blocking I/O with timeouts; it is never shared
//! between threads.

const std = @import("std");
const functions = @import("functions");

pub const Spec = functions.worker.Spec;

/// A received message. Its slices are borrowed: valid until the next call
/// to `next` or `destroy` on the source that returned it.
pub const Message = struct {
    topic: []const u8,
    payload: []const u8,
    qos: u1 = 0,
    retained: bool = false,
    /// Pass to `ack` once the message is stored; null if none is needed.
    ack_token: ?u64 = null,
    /// For scheduled sources: the time this message stands for.
    scheduled_at_ms: ?i64 = null,
};

pub const Source = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Connect and subscribe. A failure leaves the source unusable;
        /// the runner destroys it and creates a new one.
        connect: *const fn (*anyopaque) anyerror!void,
        /// The next message, or null when `timeout_ms` passes first. Keeps
        /// the connection alive.
        next: *const fn (*anyopaque, timeout_ms: u32) anyerror!?Message,
        /// Tell the remote end a message is stored.
        ack: *const fn (*anyopaque, token: u64) anyerror!void,
        /// Keep the connection alive while the runner is not reading.
        keepalive: *const fn (*anyopaque) anyerror!void,
        /// Disconnect and free the source.
        destroy: *const fn (*anyopaque) void,
    };

    pub fn connect(self: Source) !void {
        return self.vtable.connect(self.ptr);
    }

    pub fn next(self: Source, timeout_ms: u32) !?Message {
        return self.vtable.next(self.ptr, timeout_ms);
    }

    pub fn ack(self: Source, token: u64) !void {
        return self.vtable.ack(self.ptr, token);
    }

    pub fn keepalive(self: Source) !void {
        return self.vtable.keepalive(self.ptr);
    }

    pub fn destroy(self: Source) void {
        self.vtable.destroy(self.ptr);
    }
};

/// What a source is created for. Borrowed for the duration of `create`;
/// a source copies what it keeps.
pub const Target = struct {
    tenant_id: []const u8,
    worker: []const u8,
    spec: *const Spec,
};

/// Creates sources for runners. Called on the runner's thread, so it must
/// be thread-safe.
pub const Factory = struct {
    context: ?*anyopaque = null,
    create: *const fn (?*anyopaque, std.mem.Allocator, Target) anyerror!Source,
};
