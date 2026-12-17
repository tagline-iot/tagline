//! Typed, single-threaded actor runtime on the libuv loop: the port of the
//! OCaml `eio_actor` library (ADR-0004). See docs/lns-port/PORTING.md (D1).

pub const Behavior = @import("loop_actor/behavior.zig");
pub const Mailbox = @import("loop_actor/mailbox.zig");
pub const DeadLetters = @import("loop_actor/dead_letters.zig");
pub const ActorRef = @import("loop_actor/actor_ref.zig");
pub const Context = @import("loop_actor/context.zig");
pub const Actor = @import("loop_actor/actor.zig");
pub const Scope = @import("loop_actor/scope.zig");
pub const Ask = @import("loop_actor/ask.zig");
pub const Registry = @import("loop_actor/registry.zig");
pub const Supervisor = @import("loop_actor/supervisor.zig");
pub const ActorSystem = @import("loop_actor/actor_system.zig");
pub const log = @import("loop_actor/log.zig");

// PORT STATUS
// source: lib/eio_actor (library root)
// status: complete (all modules; see docs/lns-port/PORTING.md §10)
