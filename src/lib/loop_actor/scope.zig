//! `Eio.Switch` for the loop runtime: a cancellation scope that counts the
//! fibers attached to it (actors, supervisor management fibers).
//!
//! `fail(err)` records the first failure and cancels every attached fiber
//! (`Eio.Switch.fail`). Fibers detach when they end; `isIdle` is what
//! `Eio.Switch.run` waits for. A child scope is cancelled with its parent.

const std = @import("std");
const core = @import("../async/async_core.zig");

const Scope = @This();

queue: *core.RunQueue,
cancel_ctx: core.Cancel = .{},
parent_hook: core.Cancel.Hook = .{ .fire = onParentCancel },
parent: ?*Scope = null,
live: usize = 0,
failure: ?anyerror = null,
/// Woken whenever `live` drops to zero.
idle: core.Condition,

pub fn init(queue: *core.RunQueue) Scope {
    return .{ .queue = queue, .idle = .init(queue) };
}

/// A scope cancelled together with `parent` (`Eio.Switch.run` nested in a
/// fiber of `parent`). Must not move after `attachTo`.
pub fn attachTo(self: *Scope, parent: *Scope) error{Canceled}!void {
    self.parent = parent;
    try parent.cancel_ctx.register(&self.parent_hook);
}

/// Unlinks from the parent; call when the scope is finished with.
pub fn detachFromParent(self: *Scope) void {
    if (self.parent) |p| p.cancel_ctx.unregister(&self.parent_hook);
    self.parent = null;
}

fn onParentCancel(hook: *core.Cancel.Hook) void {
    const self: *Scope = @fieldParentPtr("parent_hook", hook);
    self.cancelAll(error.Canceled);
}

pub fn isCancelled(self: *const Scope) bool {
    return self.cancel_ctx.canceled;
}

/// `Eio.Switch.check`.
pub fn check(self: *const Scope) error{Canceled}!void {
    if (self.cancel_ctx.canceled) return error.Canceled;
}

/// `Eio.Switch.fail`: the first failure wins; cancels every fiber.
pub fn fail(self: *Scope, err: anyerror) void {
    self.cancelAll(err);
}

fn cancelAll(self: *Scope, err: anyerror) void {
    if (self.failure == null) self.failure = err;
    self.cancel_ctx.cancel();
}

/// A fiber starts on this scope (`Fiber.fork ~sw`).
pub fn enter(self: *Scope) void {
    self.live += 1;
}

/// A fiber of this scope has ended.
pub fn exit(self: *Scope) void {
    std.debug.assert(self.live > 0);
    self.live -= 1;
    if (self.live == 0) self.idle.broadcast();
}

pub fn isIdle(self: *const Scope) bool {
    return self.live == 0;
}

// PORT STATUS
// source: Eio.Switch (used by lib/eio_actor)
// status: complete for the runtime's needs
// deviations: no `run` (the caller drives the loop until `isIdle`); no
//   resource release hooks; failure is a Zig error value.
