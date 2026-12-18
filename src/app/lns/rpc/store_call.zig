//! Submit management reads and writes to the storage worker service.
//!
//! OCaml handlers await these calls directly. In the Zig port each operation
//! is embedded in its owning request state and completes on the loop thread.
//! The operation and its context must remain alive until `done` runs.

const std = @import("std");
const store = @import("../store.zig");
const Result = @import("../../../lib/result.zig").Result;
const observability = @import("../../../lib/observability.zig");
const ApiError = @import("api_error.zig").ApiError;
const domain = @import("../domain.zig");
const RequestContext = @import("request_context.zig");

pub const StoreCall = struct {
    service: *store.Service.Service,
    retry_after_ms: i64,
    observer: observability.Observer,

    pub fn init(
        service: *store.Service.Service,
        retry_after_ms: i64,
        observer: observability.Observer,
    ) StoreCall {
        return .{ .service = service, .retry_after_ms = retry_after_ms, .observer = observer };
    }

    pub const Mode = enum { read, write };

    /// An admitted storage job. Construct it inside the request state that
    /// owns `context`; after `start` accepts the job, keep this value and its
    /// context alive until `done` fires.
    pub fn Operation(comptime Context: type, comptime T: type, comptime E: type) type {
        return struct {
            const Self = @This();
            const Db = store.T;
            const StorageOp = store.Service.Op(*Self, T, E);

            context: Context,
            operation: *const fn (Context, *Db) anyerror!Result(T, E),
            map_job_error: *const fn (E) ApiError,
            done: *const fn (Context, anyerror!Result(T, ApiError)) void,
            storage_op: StorageOp = undefined,
            observer: observability.Observer = undefined,
            parent: observability.Context = .empty,
            mode: Mode = .read,
            retry_after_ms: i64 = 0,
            started_ns: i64 = 0,

            /// Queue the operation. A non-null error means admission failed
            /// immediately and `done` will not run.
            pub fn start(
                self: *Self,
                calls: *const StoreCall,
                mode: Mode,
                parent: observability.Context,
            ) ?ApiError {
                self.observer = calls.observer;
                self.parent = parent;
                self.mode = mode;
                self.retry_after_ms = calls.retry_after_ms;
                self.started_ns = calls.observer.nowNs();
                self.storage_op = .{
                    .context = self,
                    .operation = run,
                    .done = complete,
                };

                const rejected = switch (mode) {
                    .read => self.storage_op.read(calls.service),
                    .write => self.storage_op.write(calls.service, .normal),
                };
                if (rejected) |failure| {
                    self.record(.rejected);
                    return switch (failure) {
                        .overloaded => .{ .overloaded = .{ .retry_after_ms = self.retry_after_ms } },
                        .unavailable => .{ .unavailable = .storage_unavailable },
                        .job_error => |job_error| self.map_job_error(job_error),
                    };
                }
                return null;
            }

            fn run(self: *Self, db: *Db) anyerror!Result(T, E) {
                return self.operation(self.context, db);
            }

            fn complete(self: *Self, outcome: anyerror!Result(T, store.Service.Error(E))) void {
                const result = outcome catch |err| {
                    self.record(.raised);
                    self.done(self.context, err);
                    return;
                };
                switch (result) {
                    .ok => |value| {
                        self.record(.succeeded);
                        self.done(self.context, .{ .ok = value });
                    },
                    .err => |failure| {
                        const api_error = switch (failure) {
                            .overloaded => ApiError{ .overloaded = .{ .retry_after_ms = self.retry_after_ms } },
                            .unavailable => ApiError{ .unavailable = .storage_unavailable },
                            .job_error => |job_error| self.map_job_error(job_error),
                        };
                        self.record(.rejected);
                        self.done(self.context, .{ .ok = .{ .err = api_error } });
                    },
                }
            }

            fn record(self: *Self, outcome: observability.Outcome) void {
                const now = self.observer.nowNs();
                const duration = if (now >= self.started_ns) now - self.started_ns else 0;
                const event: observability.Event = switch (self.mode) {
                    .read => .storage_read,
                    .write => .storage_write,
                };
                _ = observability.recordSpan(
                    self.observer,
                    .debug,
                    event,
                    &.{},
                    duration,
                    outcome,
                    self.parent,
                );
            }
        };
    }
};

/// A cryptographic random source that fills caller-owned bytes.
pub const Random = struct {
    context: *anyopaque,
    fill: *const fn (*anyopaque, []u8) void,
};

/// Audit data for a management write. Generates a positive correlation ID,
/// retrying the zero value just as the OCaml helper does.
pub fn managementContext(
    request: *const RequestContext.Authorized,
    now_ms: i64,
    random: Random,
) store.Management.Context {
    while (true) {
        var raw: [8]u8 = undefined;
        random.fill(random.context, &raw);
        const signed = std.mem.readInt(i64, &raw, .little);
        const positive = signed & std.math.maxInt(i64);
        const correlation_id = domain.CorrelationId.ofInt64(positive) catch continue;
        return .{
            .key_id = request.principal.key_id,
            .request_id = request.request_id,
            .correlation_id = correlation_id,
            .now_ms = now_ms,
        };
    }
}

// PORT STATUS
// source: lib/lns_rpc/store_call.ml (+ .mli)
// todos: 0    confidence: medium
// note: asynchronous `Operation` replaces Eio's direct return; the caller
//       supplies the mapping from its storage error type to `ApiError`
