//! Responses completed after the handler returns.
//!
//! A handler that hands work to another thread calls `ctx.deferResponse()`
//! and returns. The server keeps the connection open, moves the response
//! (including headers middleware already set) into the `Deferred`, and the
//! owner of the work later fills `response()` and calls `finish()` on the
//! event-loop thread. If the client disconnects first, `finish()` only
//! releases memory.

const std = @import("std");
const request_mod = @import("request.zig");
const response_mod = @import("response.zig");

pub const Deferred = struct {
    allocator: std.mem.Allocator,
    res: response_mod.Response,
    method: request_mod.Method = .GET,
    /// Set by the server once the handler has returned; cleared when the
    /// connection closes.
    connection: ?*anyopaque = null,
    send_fn: ?*const fn (*Deferred) void = null,
    attached: bool = false,

    pub fn create(allocator: std.mem.Allocator) !*Deferred {
        const self = try allocator.create(Deferred);
        self.* = .{ .allocator = allocator, .res = response_mod.Response.init(allocator) };
        return self;
    }

    /// The response to fill before `finish`.
    pub fn response(self: *Deferred) *response_mod.Response {
        return &self.res;
    }

    /// Send the response, or drop it if the client has gone, and free this
    /// object. Call exactly once, on the event-loop thread, from a callback
    /// that runs after the handler returned.
    pub fn finish(self: *Deferred) void {
        std.debug.assert(self.attached);
        if (self.connection != null) {
            if (self.send_fn) |send| send(self);
        }
        self.res.deinit();
        self.allocator.destroy(self);
    }

    /// Called by the server when the connection closes before `finish`.
    pub fn detach(self: *Deferred) void {
        self.connection = null;
    }
};
