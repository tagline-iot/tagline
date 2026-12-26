//! Typed, single-threaded actor runtime on the libuv loop: the port of the
//! OCaml `eio_actor` library (ADR-0004). See docs/lns-port/PORTING.md (D1).

pub const Behavior = @import("actor/behavior.zig");
pub const Mailbox = @import("actor/mailbox.zig");
pub const DeadLetters = @import("actor/dead_letters.zig");
pub const ActorRef = @import("actor/actor_ref.zig");
pub const Context = @import("actor/context.zig");
pub const Actor = @import("actor/actor.zig");
pub const Scope = @import("actor/scope.zig");
pub const Ask = @import("actor/ask.zig");
pub const Registry = @import("actor/registry.zig");
pub const Supervisor = @import("actor/supervisor.zig");
pub const ActorSystem = @import("actor/actor_system.zig");
pub const log = @import("actor/log.zig");

// PORT STATUS
// source: lib/eio_actor (library root)
// status: complete (all modules; see docs/lns-port/PORTING.md §10)
