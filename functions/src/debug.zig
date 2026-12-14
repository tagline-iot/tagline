//! The debugger for functions, workers and jobs (ADR-0013 Debugger core): a
//! Chrome DevTools Protocol server for one run, on the run's own thread.
//!
//! - `Session` is one client debugging one run; `runtime.Request.debug`
//!   attaches it.
//! - `run.run` runs one invocation under a client, against a snapshot of
//!   the tenant data, in a thread or a sandbox process.
//! - `Channel` carries the protocol's messages; `channel.Script` is a
//!   scripted client for tests.

pub const session = @import("debug/session.zig");
pub const channel = @import("debug/channel.zig");
pub const run = @import("debug/run.zig");

pub const Session = session.Session;
pub const Clock = session.Clock;
pub const Channel = channel.Channel;

test {
    _ = session;
    _ = channel;
    _ = run;
    _ = @import("debug/session_test.zig");
}
