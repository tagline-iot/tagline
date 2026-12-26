//! Internal LNS client for commissioning and LoRaWAN 1.0.4 joins (OCaml
//! `lib/lns_join_client`).
//!
//! Calls complete asynchronously on the loop thread: each method encodes
//! its request at once (arguments need not outlive the call) and later runs
//! `on_done(context, result)` exactly once, never inside the call itself
//! for the in-process client. Results are allocated in the caller's
//! `arena`, which must outlive the call.
//! Each call sends at most one request. A timeout or lost reply can occur
//! after commit; retrying with the same request ID replays the committed
//! result. Destroy the client only once no call is in flight.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uv = @import("../../lib/uv.zig");
const wire = @import("../../lib/thrift/wire.zig");
const transport = @import("../../lib/thrift/transport.zig");
const core = @import("../../lib/async/async_core.zig");
const O = @import("../../lib/observability.zig");
const Result = @import("../../lib/result.zig").Result;
const Db = @import("../../lib/db/lns_storage.zig").Db;
const domain = @import("domain.zig");
const join = @import("join.zig");

pub const Join = join.Join;
const Rpc = Join.JoinService;

const limits = wire.default_limits;

pub const Error = union(enum) {
    unavailable,
    timeout,
    rejected: Join.JoinRejectReason,
};

pub const CommissioningError = union(enum) {
    unavailable,
    timeout,
    invalid_argument: struct { field: []const u8, reason: []const u8 },
    not_found,
    conflict: []const u8,
    resource_in_use: []const Join.ResourceRef,
    overloaded: struct { retry_after_ms: i64 },
};

/// `on_done` for a method answering `V` or `E`.
pub fn Callback(comptime V: type, comptime E: type) type {
    return *const fn (context: ?*anyopaque, result: Result(V, E)) void;
}

const InProcess = struct {
    handler: join.Service.Handler,
    dispatcher: join.Service.Dispatcher,
    sync: wire.Rpc.Dispatch,
};

pub const Client = struct {
    gpa: Allocator,
    clock: core.Clock,
    budget_ns: u64,
    target: union(enum) {
        unix: struct { loop: uv.Loop, path: []u8 },
        in_process: InProcess,
    },

    /// OCaml: the timeout must be finite, at least 1 ns and below 5 s.
    fn validBudget(timeout_ns: u64) bool {
        return timeout_ns >= 1 and timeout_ns < 5 * std.time.ns_per_s;
    }

    /// Open a fresh Unix connection for each call. `timeout_ns` covers
    /// connection establishment and the RPC. An invalid timeout, or an
    /// empty path or one containing NUL, is `error.InvalidArgument`.
    pub fn unixSocket(gpa: Allocator, loop: uv.Loop, clock: core.Clock, timeout_ns: u64, path: []const u8) error{ InvalidArgument, OutOfMemory }!*Client {
        if (!validBudget(timeout_ns)) return error.InvalidArgument;
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .clock = clock, .budget_ns = timeout_ns, .target = .{ .unix = .{ .loop = loop, .path = try gpa.dupe(u8, path) } } };
        return self;
    }

    /// Run the same JoinService handler in the caller's process. The caller
    /// owns `db` and keeps it open. The synchronous handler cannot be
    /// interrupted; an over-budget reply is discarded when it returns.
    /// `observer` records the service's `join_handle` spans.
    pub fn inProcessForDevelopment(gpa: Allocator, clock: core.Clock, timeout_ns: u64, observer: O.Observer, boot_id: []const u8, now: join.Commissioning.Clock, db: *Db) error{ InvalidArgument, OutOfMemory }!*Client {
        if (!validBudget(timeout_ns)) return error.InvalidArgument;
        const self = try gpa.create(Client);
        self.* = .{ .gpa = gpa, .clock = clock, .budget_ns = timeout_ns, .target = .{ .in_process = undefined } };
        const p = &self.target.in_process;
        p.handler = .{ .observer = observer, .boot_id = boot_id, .clock = now, .db = db };
        p.dispatcher = join.Service.dispatcher(limits, &p.handler);
        p.sync = p.dispatcher.dispatch();
        return self;
    }

    pub fn destroy(self: *Client) void {
        switch (self.target) {
            .unix => |u| self.gpa.free(u.path),
            .in_process => {},
        }
        self.gpa.destroy(self);
    }

    // ------------------------------------------------------------ calls

    /// [trace] is sent as `ctx.traceparent`/`ctx.tracestate` when it holds
    /// a span. Only a declared `JoinRejected` returns `rejected`; transport,
    /// protocol and other service errors return `unavailable`.
    pub fn handleJoinRequest(self: *Client, arena: Allocator, request_id: []const u8, trace: O.Context, request: Join.JoinRequest, context: ?*anyopaque, on_done: Callback(Join.JoinAccepted, Error)) void {
        const M = Method("handleJoinRequest", Join.JoinAccepted, Error, joinDeclared, .timeout, .unavailable);
        M.start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Join.JoinRequest) Allocator.Error!Rpc.handleJoinRequest_args {
                return .{ .ctx = ctx, .request = try boxed(a, v) };
            }
        }.args, request);
    }

    /// Prepare a credential with a 16-byte AppKey. The returned metadata
    /// contains no key material.
    pub fn prepareCredential(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, dev_eui: domain.Eui64, join_eui: domain.Eui64, app_key: []const u8, context: ?*anyopaque, on_done: Callback(Join.Credential, CommissioningError)) void {
        const Ids = struct { tenant: domain.TenantId, dev: domain.Eui64, join: domain.Eui64, key: []const u8 };
        Commissioning("prepareCredential", Join.Credential).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Ids) Allocator.Error!Rpc.prepareCredential_args {
                return .{ .ctx = ctx, .credential = try boxed(a, Join.CredentialPrepare{
                    .tenant_id = try a.dupe(u8, v.tenant.toString()),
                    .dev_eui = try euiText(a, v.dev),
                    .join_eui = try euiText(a, v.join),
                    .app_key = v.key,
                }) };
            }
        }.args, Ids{ .tenant = tenant_id, .dev = dev_eui, .join = join_eui, .key = app_key });
    }

    const Ref = struct { tenant: domain.TenantId, dev: domain.Eui64, ref: []const u8 };

    /// Activate an existing prepared credential for this tenant and device.
    pub fn activateCredential(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, dev_eui: domain.Eui64, credential_ref: []const u8, context: ?*anyopaque, on_done: Callback(Join.Credential, CommissioningError)) void {
        Commissioning("activateCredential", Join.Credential).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Ref) Allocator.Error!Rpc.activateCredential_args {
                return .{ .ctx = ctx, .tenant_id = try a.dupe(u8, v.tenant.toString()), .dev_eui = try euiText(a, v.dev), .credential_ref = v.ref };
            }
        }.args, Ref{ .tenant = tenant_id, .dev = dev_eui, .ref = credential_ref });
    }

    /// Delete a credential while preserving its nonce history. Pending
    /// handoffs are reported as `resource_in_use`.
    pub fn deleteCredential(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, dev_eui: domain.Eui64, credential_ref: []const u8, context: ?*anyopaque, on_done: Callback(void, CommissioningError)) void {
        Commissioning("deleteCredential", void).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Ref) Allocator.Error!Rpc.deleteCredential_args {
                return .{ .ctx = ctx, .tenant_id = try a.dupe(u8, v.tenant.toString()), .dev_eui = try euiText(a, v.dev), .credential_ref = v.ref };
            }
        }.args, Ref{ .tenant = tenant_id, .dev = dev_eui, .ref = credential_ref });
    }

    /// Change the JoinEUI for future joins. The credential reference,
    /// AppKey and nonce history are preserved.
    pub fn updateCredentialJoinEui(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, dev_eui: domain.Eui64, credential_ref: []const u8, join_eui: domain.Eui64, context: ?*anyopaque, on_done: Callback(Join.Credential, CommissioningError)) void {
        const Update = struct { ref: Ref, join: domain.Eui64 };
        Commissioning("setCredentialJoinEui", Join.Credential).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Update) Allocator.Error!Rpc.setCredentialJoinEui_args {
                return .{
                    .ctx = ctx,
                    .tenant_id = try a.dupe(u8, v.ref.tenant.toString()),
                    .dev_eui = try euiText(a, v.ref.dev),
                    .credential_ref = v.ref.ref,
                    .join_eui = try euiText(a, v.join),
                };
            }
        }.args, Update{ .ref = .{ .tenant = tenant_id, .dev = dev_eui, .ref = credential_ref }, .join = join_eui });
    }

    /// Delete a credential and its unused join state. Retained handoffs and
    /// consumed DevNonces return `resource_in_use`.
    pub fn deleteDeviceCredential(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, dev_eui: domain.Eui64, credential_ref: []const u8, context: ?*anyopaque, on_done: Callback(void, CommissioningError)) void {
        Commissioning("deleteDeviceCredential", void).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Ref) Allocator.Error!Rpc.deleteDeviceCredential_args {
                return .{ .ctx = ctx, .tenant_id = try a.dupe(u8, v.tenant.toString()), .dev_eui = try euiText(a, v.dev), .credential_ref = v.ref };
            }
        }.args, Ref{ .tenant = tenant_id, .dev = dev_eui, .ref = credential_ref });
    }

    /// Apply a gateway handoff outcome idempotently.
    pub fn recordHandoffOutcome(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, outcome: Join.HandoffOutcome, context: ?*anyopaque, on_done: Callback(Join.HandoffState, CommissioningError)) void {
        Commissioning("recordHandoffOutcome", Join.HandoffState).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Join.HandoffOutcome) Allocator.Error!Rpc.recordHandoffOutcome_args {
                return .{ .ctx = ctx, .outcome = try boxed(a, v) };
            }
        }.args, outcome);
    }

    /// Read one page of pending handoffs eligible for restart recovery.
    pub fn listPendingHandoffs(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, page: Join.PageRequest, context: ?*anyopaque, on_done: Callback(Join.PendingHandoffPage, CommissioningError)) void {
        Commissioning("listPendingHandoffs", Join.PendingHandoffPage).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Join.PageRequest) Allocator.Error!Rpc.listPendingHandoffs_args {
                return .{ .ctx = ctx, .page = try boxed(a, v) };
            }
        }.args, page);
    }

    const GatewayLease = struct { tenant: domain.TenantId, gateway: domain.Eui64 };

    /// Atomically pause new Join-Accept handoffs for this gateway and return
    /// the IDs already retained by JoinService. The caller must release the
    /// lease after its guarded gateway operation completes.
    pub fn beginGatewayHandoffQuiescence(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, gateway_eui: domain.Eui64, context: ?*anyopaque, on_done: Callback(Join.GatewayHandoffQuiescence, CommissioningError)) void {
        Commissioning("beginGatewayHandoffQuiescence", Join.GatewayHandoffQuiescence).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: GatewayLease) Allocator.Error!Rpc.beginGatewayHandoffQuiescence_args {
                const gateway = v.gateway.toString();
                return .{ .ctx = ctx, .tenant_id = try a.dupe(u8, v.tenant.toString()), .gateway_eui = try a.dupe(u8, &gateway) };
            }
        }.args, GatewayLease{ .tenant = tenant_id, .gateway = gateway_eui });
    }

    /// Release a gateway handoff lease. Releasing after a lost reply is safe.
    pub fn endGatewayHandoffQuiescence(self: *Client, arena: Allocator, trace: O.Context, request_id: []const u8, tenant_id: domain.TenantId, gateway_eui: domain.Eui64, token: []const u8, context: ?*anyopaque, on_done: Callback(void, CommissioningError)) void {
        const Lease = struct { gateway: GatewayLease, token: []const u8 };
        Commissioning("endGatewayHandoffQuiescence", void).start(self, arena, context, on_done, request_id, trace, struct {
            fn args(a: Allocator, ctx: *const Join.RequestContext, v: Lease) Allocator.Error!Rpc.endGatewayHandoffQuiescence_args {
                const gateway = v.gateway.gateway.toString();
                return .{ .ctx = ctx, .tenant_id = try a.dupe(u8, v.gateway.tenant.toString()), .gateway_eui = try a.dupe(u8, &gateway), .token = try a.dupe(u8, v.token) };
            }
        }.args, Lease{ .gateway = .{ .tenant = tenant_id, .gateway = gateway_eui }, .token = token });
    }
};

fn boxed(arena: Allocator, value: anytype) Allocator.Error!*const @TypeOf(value) {
    const p = try arena.create(@TypeOf(value));
    p.* = value;
    return p;
}

fn euiText(arena: Allocator, value: domain.Eui64) Allocator.Error![]const u8 {
    const text = value.toString();
    return arena.dupe(u8, &text);
}

fn joinDeclared(e: Rpc.handleJoinRequest_exception) Error {
    return switch (e) {
        .rejected => |r| .{ .rejected = r.reason },
        .invalid, .conflict, .overloaded, .unavailable => .unavailable,
    };
}

fn commissioningDeclared(e: anytype) CommissioningError {
    return switch (e) {
        inline else => |v, tag| {
            const name = @tagName(tag);
            if (comptime std.mem.eql(u8, name, "invalid")) return .{ .invalid_argument = .{ .field = v.field, .reason = v.reason } };
            if (comptime std.mem.eql(u8, name, "not_found")) return .not_found;
            if (comptime std.mem.eql(u8, name, "conflict")) return .{ .conflict = v.reason };
            if (comptime std.mem.eql(u8, name, "in_use")) return .{ .resource_in_use = v.dependents };
            if (comptime std.mem.eql(u8, name, "overloaded")) return .{ .overloaded = .{ .retry_after_ms = v.retry_after_ms } };
            if (comptime std.mem.eql(u8, name, "unavailable")) return .unavailable;
            @compileError("unmapped JoinService exception " ++ name);
        },
    };
}

fn Commissioning(comptime name: []const u8, comptime V: type) type {
    const Exc = @field(Rpc, name ++ "_exception");
    const map = struct {
        fn f(e: Exc) CommissioningError {
            return commissioningDeclared(e);
        }
    }.f;
    return Method(name, V, CommissioningError, map, .timeout, .unavailable);
}

// ------------------------------------------------------------ requests

/// The generated client's transport while encoding: it keeps the request
/// bytes and answers nothing.
const Captured = enum { captured };

const Capture = struct {
    out: *[]const u8,
    arena: Allocator,

    pub fn call(self: Capture, _: Allocator, request: []const u8) Allocator.Error!wire.Result([]const u8, Captured) {
        self.out.* = try self.arena.dupe(u8, request);
        return .{ .err = .captured };
    }
};

/// The generated client's transport while decoding: the reply received.
const Replay = struct {
    reply: []const u8,

    pub fn call(self: Replay, _: Allocator, _: []const u8) Allocator.Error!wire.Result([]const u8, Captured) {
        return .{ .ok = self.reply };
    }
};

const Outcome = union(enum) { reply: []const u8, timeout, unavailable };

/// One call in flight (OCaml: the fiber inside `Timeout.run`).
const Request = struct {
    client: *Client,
    /// The caller's: decoded results are allocated here.
    result_arena: Allocator,
    arena_state: std.heap.ArenaAllocator,
    request: []const u8 = "",
    deliver: *const fn (*Request, Outcome) void,
    context: ?*anyopaque,
    on_done: *const anyopaque,
    conn: ?*transport.Client = null,
    exchange: transport.Client.Exchange = .{ .request = "", .on_done = onExchange },
    budget: core.Clock.Timer = .{ .task = .{ .run = onBudget } },
    step: core.Clock.Timer = .{ .task = .{ .run = onStep } },
    started_ns: u64 = 0,
    done: bool = false,

    fn arena(self: *Request) Allocator {
        return self.arena_state.allocator();
    }

    fn launch(self: *Request) void {
        const client = self.client;
        self.started_ns = client.clock.now();
        switch (client.target) {
            // The handler runs on a later loop turn, never inside the caller.
            .in_process => client.clock.sleepUntil(&self.step, 0),
            .unix => |u| {
                client.clock.sleep(&self.budget, client.budget_ns);
                self.exchange.request = self.request;
                self.conn = transport.Client.connect(client.gpa, u.loop, client.clock, u.path, .{ .limits = limits }) catch {
                    self.finish(.unavailable);
                    return;
                };
                self.conn.?.call(&self.exchange);
            },
        }
    }

    /// Report `outcome` once, then release the connection and the request
    /// on a later loop turn.
    fn finish(self: *Request, outcome: Outcome) void {
        if (self.done) return;
        self.done = true;
        self.client.clock.cancel(&self.budget);
        const over_budget = self.client.clock.now() -| self.started_ns >= self.client.budget_ns;
        self.deliver(self, switch (outcome) {
            .reply => if (over_budget) .timeout else outcome,
            else => outcome,
        });
        self.client.clock.sleepUntil(&self.step, 0);
    }

    fn onExchange(exchange: *transport.Client.Exchange, r: wire.Result([]const u8, transport.Error)) void {
        const self: *Request = @fieldParentPtr("exchange", exchange);
        self.finish(switch (r) {
            .ok => |bytes| .{ .reply = bytes },
            .err => .unavailable,
        });
    }

    fn onBudget(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Request = @fieldParentPtr("budget", timer);
        self.finish(.timeout);
    }

    fn onStep(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Request = @fieldParentPtr("step", timer);
        if (!self.done) return self.runInProcess();
        if (self.conn) |conn| conn.destroy();
        const gpa = self.client.gpa;
        self.arena_state.deinit();
        gpa.destroy(self);
    }

    /// OCaml: read the envelope for the method name, then dispatch.
    fn runInProcess(self: *Request) void {
        const p = &self.client.target.in_process;
        const name = switch (wire.Rpc.envelope(limits, self.request)) {
            .ok => |e| e.header.name,
            .err => return self.finish(.unavailable),
        };
        const reply = p.sync.run(self.arena(), name, self.request) catch return self.finish(.unavailable);
        self.finish(.{ .reply = reply });
    }
};

fn Method(comptime name: []const u8, comptime V: type, comptime E: type, comptime declared: anytype, comptime timeout_err: E, comptime unavailable_err: E) type {
    const invoke = @field(Rpc.Client, name);
    return struct {
        const Cb = Callback(V, E);

        fn deliver(req: *Request, outcome: Outcome) void {
            const on_done: Cb = @ptrCast(@alignCast(req.on_done));
            const result: Result(V, E) = switch (outcome) {
                .timeout => .{ .err = timeout_err },
                .unavailable => .{ .err = unavailable_err },
                .reply => |bytes| decoded: {
                    const r = invoke(Captured, req.result_arena, limits, Replay{ .reply = bytes }, false, 1, undefined_args) catch break :decoded .{ .err = unavailable_err };
                    break :decoded switch (r) {
                        .ok => |v| .{ .ok = v },
                        .err => |e| switch (e) {
                            .declared => |d| .{ .err = declared(d) },
                            .transport, .application, .decode, .invalid_reply => .{ .err = unavailable_err },
                        },
                    };
                },
            };
            on_done(req.context, result);
        }

        const Args = @field(Rpc, name ++ "_args");
        /// Decoding never reads the arguments; the replayed reply is all
        /// the generated client looks at once it encoded them again.
        const undefined_args: Args = .{};

        fn start(client: *Client, result_arena: Allocator, context: ?*anyopaque, on_done: Cb, request_id: []const u8, trace: O.Context, comptime build: anytype, value: anytype) void {
            const req = client.gpa.create(Request) catch return on_done(context, .{ .err = unavailable_err });
            req.* = .{ .client = client, .result_arena = result_arena, .arena_state = .init(client.gpa), .deliver = deliver, .context = context, .on_done = on_done };
            encode(req, request_id, trace, build, value) catch {
                req.done = true;
                on_done(context, .{ .err = unavailable_err });
                req.arena_state.deinit();
                client.gpa.destroy(req);
                return;
            };
            req.launch();
        }

        fn encode(req: *Request, request_id: []const u8, trace: O.Context, comptime build: anytype, value: anytype) Allocator.Error!void {
            const a = req.arena();
            const traceparent: ?[]const u8 = if (trace.traceparent()) |tp| try a.dupe(u8, &tp) else null;
            const tracestate: ?[]const u8 = if (trace.tracestate()) |ts| try a.dupe(u8, ts) else null;
            const ctx = try boxed(a, Join.RequestContext{ .request_id = try a.dupe(u8, request_id), .traceparent = traceparent, .tracestate = tracestate });
            const args = try build(a, ctx, value);
            _ = try invoke(Captured, a, limits, Capture{ .out = &req.request, .arena = a }, false, 1, args);
            if (req.request.len == 0) return error.OutOfMemory;
        }
    };
}

// PORT STATUS
// source: lib/lns_join_client/lns_join_client.ml (+ .mli)
// todos: 0    confidence: medium
// note: blocking fiber calls → callbacks on the loop thread; the generated
//       client encodes through a capturing transport and decodes through a
//       replaying one; `Timeout.run` → a `core.Clock` budget timer covering
//       connect + exchange, and an over-budget reply is a timeout as in
//       OCaml; Eio cancellation has no equivalent (no in-flight cancel)
