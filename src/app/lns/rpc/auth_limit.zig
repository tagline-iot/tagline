//! Rate limit of failed authentications per connection (ADR-0006 §10.5,
//! §13). A connection that fails `max_failures` times within a fixed
//! `window` is refused further authentication attempts until the window
//! ends; refused attempts are answered `Overloaded` without touching
//! storage or running PBKDF2. Successful authentications do not reset the
//! count. OCaml `lib/lns_rpc/auth_limit.ml`.
//!
//! The server gives every accepted connection its own `Limiter` (OCaml:
//! Eio fiber-local storage, `with_connection`/`current`); calls outside a
//! served connection have none.

const std = @import("std");

pub const Config = struct {
    /// Positive.
    max_failures: i64,
    /// Seconds, finite and positive.
    window: f64,

    pub fn check(self: Config) error{InvalidArgument}!void {
        if (self.max_failures <= 0) return error.InvalidArgument;
        if (!std.math.isFinite(self.window) or self.window <= 0) return error.InvalidArgument;
    }
};

/// Times are monotonic nanoseconds (OCaml `Mtime.t`).
pub const Limiter = struct {
    max_failures: i64,
    window_ns: u64,
    started: ?u64 = null,
    failures: i64 = 0,

    /// Fails like `Config.check`, or when the window exceeds `Mtime.Span`.
    pub fn init(config: Config) error{InvalidArgument}!Limiter {
        try config.check();
        const ns = config.window * 1e9;
        if (ns >= 18446744073709551615.0) return error.InvalidArgument;
        return .{ .max_failures = config.max_failures, .window_ns = @intFromFloat(ns) };
    }

    /// The end of the current window, or null when no window is open at
    /// `now` (also when its end overflows, like `Mtime.add_span`).
    fn windowEnd(self: *const Limiter, now: u64) ?u64 {
        const started = self.started orelse return null;
        const ends = std.math.add(u64, started, self.window_ns) catch return null;
        return if (now < ends) ends else null;
    }

    /// Null when admitted; otherwise the retry delay in ms (at least 1).
    pub fn admit(self: *const Limiter, now: u64) ?i64 {
        const ends = self.windowEnd(now) orelse return null;
        if (self.failures < self.max_failures) return null;
        const ms: i64 = @intCast((ends - now + 999_999) / 1_000_000);
        return @max(1, ms);
    }

    pub fn recordFailure(self: *Limiter, now: u64) void {
        if (self.windowEnd(now) != null) {
            self.failures += 1;
        } else {
            self.started = now;
            self.failures = 1;
        }
    }
};

// PORT STATUS
// source: lib/lns_rpc/auth_limit.ml (+ .mli)
// todos: 0    confidence: high
// note: `admit` returns `?i64` (null = Ok); fiber-local `with_connection`/
//       `current` → a per-connection `Limiter` owned by the server
