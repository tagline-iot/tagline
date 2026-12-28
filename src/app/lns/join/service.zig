//! JoinService RPC dispatch for the private join database (OCaml
//! `lib/lns_join/service.ml`).
//!
//! `boot_id` identifies the current host boot; the clock must share the
//! time base used for RX1 deadlines. `handleJoinRequest` runs in a
//! `join_handle` span whose parent is the caller's `ctx.traceparent`, or a
//! new root when it is absent or invalid. Commissioning and handoff methods
//! run in a `join_service` span parented the same way; `health` is not
//! traced. Spans carry no request fields or key material.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("../../../lib/thrift/wire.zig");
const observability = @import("../../../lib/observability.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Result = @import("compat").Result;
const domain = @import("../domain.zig");
const C = @import("commissioning.zig");

pub const idl = @import("join.zig").Join;
const Rpc = idl.JoinService;

/// A handler bug: an impossible Commissioning error for the method. The
/// transport answers `INTERNAL_ERROR` (OCaml `failwith`).
const Unexpected = error{UnexpectedJoinServiceTransitionError};

fn Input(comptime V: type) type {
    return Result(V, C.Error);
}

fn invalid(comptime V: type, field: []const u8, reason: []const u8) Input(V) {
    return .{ .err = .{ .invalid_argument = .{ .field = field, .reason = reason } } };
}

fn required(comptime V: type, field: []const u8, value: ?V) Input(V) {
    return if (value) |v| .{ .ok = v } else invalid(V, field, "missing");
}

fn requestId(ctx: ?*const idl.RequestContext) Input([]const u8) {
    const c = ctx orelse return invalid([]const u8, "ctx", "missing");
    const id = c.request_id;
    if (id.len < 1 or id.len > 128) return invalid([]const u8, "ctx.request_id", "malformed");
    for (id) |ch| if (ch < '!' or ch > '~') return invalid([]const u8, "ctx.request_id", "malformed");
    return .{ .ok = id };
}

/// OCaml `parse`: the value must decode and re-encode to itself.
fn tenant(field: []const u8, value: []const u8) Input(domain.TenantId) {
    const parsed = domain.TenantId.ofString(value) catch return invalid(domain.TenantId, field, "malformed");
    if (!std.mem.eql(u8, parsed.toString(), value)) return invalid(domain.TenantId, field, "malformed");
    return .{ .ok = parsed };
}

fn eui(field: []const u8, value: []const u8) Input(domain.Eui64) {
    const parsed = domain.Eui64.ofString(value) catch return invalid(domain.Eui64, field, "malformed");
    const text = parsed.toString();
    if (!std.mem.eql(u8, &text, value)) return invalid(domain.Eui64, field, "malformed");
    return .{ .ok = parsed };
}

fn devAddr(value: []const u8) Input(domain.DevAddr) {
    const field = "request.allocation.active_dev_addrs";
    const parsed = domain.DevAddr.ofString(value) catch return invalid(domain.DevAddr, field, "malformed");
    const text = parsed.toString();
    if (!std.mem.eql(u8, &text, value)) return invalid(domain.DevAddr, field, "malformed");
    return .{ .ok = parsed };
}

fn int(field: []const u8, min: i64, max: i64, n: i64) Input(i64) {
    if (n < min or n > max) return invalid(i64, field, "out_of_range");
    return .{ .ok = n };
}

fn decodePlan(plan: idl.Rx1Plan) Input(C.Rx1Plan) {
    const gateway_eui = switch (eui("request.rx1_plan.gateway_eui", plan.gateway_eui)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const frequency_hz = switch (int("request.rx1_plan.frequency_hz", 863_000_000, 870_000_000, plan.frequency_hz)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const timing: C.Rx1Timing = if (plan.station_timing) |s| blk: {
        if (plan.concentrator_tmst != -1) return invalid(C.Rx1Plan, "request.rx1_plan.concentrator_tmst", "conflicting_timing");
        break :blk .{ .station = .{ .xtime = s.xtime, .rctx = s.rctx, .rx_delay_s = s.rx_delay_s } };
    } else .{ .tmst = plan.concentrator_tmst };
    return .{ .ok = .{
        .gateway_eui = gateway_eui,
        .frequency_hz = frequency_hz,
        .timing = timing,
        .data_rate = plan.data_rate,
        .coding_rate = plan.coding_rate,
        .power_dbm = plan.power_dbm,
        .deadline_monotonic_ms = plan.deadline_monotonic_ms,
    } };
}

fn decodeAllocation(arena: Allocator, allocation: idl.DevAddrAllocation) Allocator.Error!Input(C.Allocation) {
    const text = allocation.net_id;
    if (text.len != 6) return invalid(C.Allocation, "request.allocation.net_id", "malformed");
    var net_id: i64 = 0;
    for (text) |digit| {
        const nibble = std.fmt.charToDigit(digit, 16) catch return invalid(C.Allocation, "request.allocation.net_id", "malformed");
        net_id = (net_id << 4) | nibble;
    }
    const next_nwk_addr = switch (int("request.allocation.next_nwk_addr", 1, 33_554_431, allocation.next_nwk_addr)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    if (allocation.active_dev_addrs.len > 32) return invalid(C.Allocation, "request.allocation.active_dev_addrs", "out_of_range");
    const addresses = try arena.alloc(domain.DevAddr, allocation.active_dev_addrs.len);
    for (allocation.active_dev_addrs, addresses) |raw, *out| out.* = switch (devAddr(raw)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{ .net_id = net_id, .next_nwk_addr = next_nwk_addr, .active_dev_addrs = addresses } };
}

fn decodeRequest(arena: Allocator, request: *const idl.JoinRequest) Allocator.Error!Input(C.JoinRequest) {
    const tenant_id = switch (tenant("request.tenant_id", request.tenant_id)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const dev_eui = switch (eui("request.dev_eui", request.dev_eui)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const join_eui = switch (eui("request.join_eui", request.join_eui)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const rx1_plan = switch (decodePlan(request.rx1_plan)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const allocation = switch (try decodeAllocation(arena, request.allocation)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{
        .tenant_id = tenant_id,
        .dev_eui = dev_eui,
        .join_eui = join_eui,
        .rx1_plan = rx1_plan,
        .allocation = allocation,
        .credential_ref = request.credential_ref,
        .phy_payload = request.phy_payload,
        .correlation_id = request.correlation_id,
    } };
}

fn encodeCredential(arena: Allocator, credential: C.Credential) Allocator.Error!idl.Credential {
    const dev = credential.dev_eui.toString();
    const join = credential.join_eui.toString();
    return .{
        .tenant_id = try arena.dupe(u8, credential.tenant_id.toString()),
        .dev_eui = try arena.dupe(u8, &dev),
        .join_eui = try arena.dupe(u8, &join),
        .credential_ref = credential.credential_ref,
        .created_at = credential.created_at,
        .state = switch (credential.state) {
            .prepared => .PREPARED,
            .active => .ACTIVE,
        },
        .activated_at = switch (credential.state) {
            .prepared => null,
            .active => |a| a.activated_at,
        },
    };
}

fn encodeAccept(arena: Allocator, accepted: C.JoinAccepted) Allocator.Error!idl.JoinAccepted {
    const addr = accepted.dev_addr.toString();
    return .{
        .phy_payload = accepted.phy_payload,
        .activation_id = accepted.activation_id,
        .dev_addr = try arena.dupe(u8, &addr),
        .nwk_s_key = try arena.dupe(u8, accepted.session_keys.nwk_s_key.unsafeBytes()),
        .app_s_key = try arena.dupe(u8, accepted.session_keys.app_s_key.unsafeBytes()),
        .handoff_id = accepted.handoff_id,
        .next_nwk_addr = accepted.next_nwk_addr,
        .replayed = accepted.replayed,
    };
}

fn encodeRejection(reason: C.JoinRejection) idl.JoinRejectReason {
    return switch (reason) {
        .malformed_join_request => .MALFORMED_JOIN_REQUEST,
        .identity_mismatch => .IDENTITY_MISMATCH,
        .inactive_credential => .CREDENTIAL_NOT_ACTIVE,
        .bad_mic => .BAD_MIC,
        .dev_nonce_not_increasing => .DEV_NONCE_NOT_INCREASING,
        .join_nonce_exhausted => .JOIN_NONCE_EXHAUSTED,
        .address_exhausted => .ADDRESS_EXHAUSTED,
        .deadline_passed => .DEADLINE_PASSED,
    };
}

fn encodePending(arena: Allocator, handoff: C.PendingHandoff) Allocator.Error!idl.PendingHandoff {
    const plan = handoff.rx1_plan;
    var tmst: i64 = -1;
    var station: ?*const idl.StationRx1Timing = null;
    switch (plan.timing) {
        .tmst => |t| tmst = t,
        .station => |s| {
            const timing = try arena.create(idl.StationRx1Timing);
            timing.* = .{ .xtime = s.xtime, .rctx = s.rctx, .rx_delay_s = @intCast(s.rx_delay_s) };
            station = timing;
        },
    }
    const gateway = plan.gateway_eui.toString();
    return .{
        .handoff_id = handoff.handoff_id,
        .tenant_id = handoff.tenant_id,
        .dev_eui = handoff.dev_eui,
        .activation_id = handoff.activation_id,
        .correlation_id = handoff.correlation_id,
        .phy_payload = handoff.phy_payload,
        .rx1_plan = .{
            .gateway_eui = try arena.dupe(u8, &gateway),
            .concentrator_tmst = tmst,
            .station_timing = station,
            .frequency_hz = plan.frequency_hz,
            .data_rate = plan.data_rate,
            .coding_rate = plan.coding_rate,
            .power_dbm = @intCast(plan.power_dbm),
            .deadline_monotonic_ms = plan.deadline_monotonic_ms,
        },
        .status = switch (handoff.status) {
            .planned => .PLANNED,
            .submitted => .SUBMITTED,
        },
    };
}

const storage_unavailable: idl.Unavailable = .{ .reason = "storage_unavailable" };

fn missing(id: ?[]const u8) idl.NotFound {
    return .{ .resource = "join_credential", .id = id orelse "" };
}

fn dependents(arena: Allocator, resource: []const u8, ids: []const []const u8) Allocator.Error!idl.ResourceInUse {
    const refs = try arena.alloc(idl.ResourceRef, ids.len);
    for (ids, refs) |id, *r| r.* = .{ .resource = resource, .id = id };
    return .{ .dependents = refs };
}

const CredentialArgs = struct { request_id: []const u8, tenant_id: domain.TenantId, dev_eui: domain.Eui64, credential_ref: []const u8 };

fn credentialArgs(ctx: ?*const idl.RequestContext, tenant_id: ?[]const u8, dev_eui: ?[]const u8, credential_ref: ?[]const u8) Input(CredentialArgs) {
    const request_id = switch (requestId(ctx)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const t = switch (required([]const u8, "tenant_id", tenant_id)) {
        .ok => |v| switch (tenant("tenant_id", v)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        },
        .err => |e| return .{ .err = e },
    };
    const d = switch (required([]const u8, "dev_eui", dev_eui)) {
        .ok => |v| switch (eui("dev_eui", v)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        },
        .err => |e| return .{ .err = e },
    };
    const r = switch (required([]const u8, "credential_ref", credential_ref)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{ .request_id = request_id, .tenant_id = t, .dev_eui = d, .credential_ref = r } };
}

fn remoteParent(ctx: ?*const idl.RequestContext) observability.Context {
    const c = ctx orelse return .empty;
    return observability.Context.ofWire(c.traceparent, c.tracestate);
}

pub const Handler = struct {
    observer: observability.Observer,
    boot_id: []const u8,
    clock: C.Clock,
    db: *Db,

    pub fn beginGatewayHandoffQuiescence(self: *Handler, arena: Allocator, args: Rpc.beginGatewayHandoffQuiescence_args) !Result(idl.GatewayHandoffQuiescence, Rpc.beginGatewayHandoffQuiescence_exception) {
        switch (requestId(args.ctx)) {
            .ok => {},
            .err => |e| return .{ .err = .{ .invalid = .{ .field = e.invalid_argument.field, .reason = e.invalid_argument.reason } } },
        }
        const raw_tenant = args.tenant_id orelse return .{ .err = .{ .invalid = .{ .field = "tenant_id", .reason = "missing" } } };
        const raw_gateway = args.gateway_eui orelse return .{ .err = .{ .invalid = .{ .field = "gateway_eui", .reason = "missing" } } };
        const tenant_id = switch (tenant("tenant_id", raw_tenant)) {
            .ok => |v| v,
            .err => |e| return .{ .err = .{ .invalid = .{ .field = e.invalid_argument.field, .reason = e.invalid_argument.reason } } },
        };
        const gateway_eui = switch (eui("gateway_eui", raw_gateway)) {
            .ok => |v| v,
            .err => |e| return .{ .err = .{ .invalid = .{ .field = e.invalid_argument.field, .reason = e.invalid_argument.reason } } },
        };
        const acquired = C.beginGatewayHandoffQuiescence(self.db, arena, tenant_id, gateway_eui);
        return switch (acquired) {
            .ok => |lease| .{ .ok = .{ .token = lease.token, .retained_handoff_ids = lease.retained_ids } },
            .err => .{ .err = .{ .unavailable = storage_unavailable } },
        };
    }

    pub fn endGatewayHandoffQuiescence(self: *Handler, arena: Allocator, args: Rpc.endGatewayHandoffQuiescence_args) !Result(void, Rpc.endGatewayHandoffQuiescence_exception) {
        _ = arena;
        switch (requestId(args.ctx)) {
            .ok => {},
            .err => |e| return .{ .err = .{ .invalid = .{ .field = e.invalid_argument.field, .reason = e.invalid_argument.reason } } },
        }
        const raw_tenant = args.tenant_id orelse return .{ .err = .{ .invalid = .{ .field = "tenant_id", .reason = "missing" } } };
        const raw_gateway = args.gateway_eui orelse return .{ .err = .{ .invalid = .{ .field = "gateway_eui", .reason = "missing" } } };
        const tenant_id = switch (tenant("tenant_id", raw_tenant)) {
            .ok => |v| v,
            .err => |e| return .{ .err = .{ .invalid = .{ .field = e.invalid_argument.field, .reason = e.invalid_argument.reason } } },
        };
        const gateway_eui = switch (eui("gateway_eui", raw_gateway)) {
            .ok => |v| v,
            .err => |e| return .{ .err = .{ .invalid = .{ .field = e.invalid_argument.field, .reason = e.invalid_argument.reason } } },
        };
        const token = args.token orelse return .{ .err = .{ .invalid = .{ .field = "token", .reason = "missing" } } };
        return switch (C.endGatewayHandoffQuiescence(self.db, tenant_id, gateway_eui, token)) {
            .ok => .{ .ok = {} },
            .err => .{ .err = .{ .unavailable = storage_unavailable } },
        };
    }

    /// Run `f(self, arena, args)` in a `join_service` span.
    fn traced(self: *Handler, ctx: ?*const idl.RequestContext, arena: Allocator, args: anytype, comptime f: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
        const Call = struct {
            handler: *Handler,
            arena: Allocator,
            args: @TypeOf(args),

            fn run(call: @This(), _: observability.Context) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
                return f(call.handler, call.arena, call.args);
            }
        };
        return observability.withSpan(self.observer, .debug, .join_service, remoteParent(ctx), Call{ .handler = self, .arena = arena, .args = args }, Call.run);
    }

    fn joinBody(self: *Handler, arena: Allocator, request: C.JoinRequest) Result(C.JoinAccepted, C.JoinError) {
        return C.handleJoinRequest(self.db, arena, self.boot_id, self.clock, request);
    }

    pub fn handleJoinRequest(self: *Handler, arena: Allocator, args: Rpc.handleJoinRequest_args) !Result(idl.JoinAccepted, Rpc.handleJoinRequest_exception) {
        const input: Input(C.JoinRequest) = blk: {
            switch (requestId(args.ctx)) {
                .ok => {},
                .err => |e| break :blk .{ .err = e },
            }
            const request = args.request orelse break :blk invalid(C.JoinRequest, "request", "missing");
            break :blk try decodeRequest(arena, request);
        };
        const result: Result(C.JoinAccepted, C.JoinError) = switch (input) {
            .err => |e| .{ .err = .{ .request_error = e } },
            .ok => |request| blk: {
                const Call = struct {
                    handler: *Handler,
                    arena: Allocator,
                    request: C.JoinRequest,

                    fn run(call: @This(), _: observability.Context) Result(C.JoinAccepted, C.JoinError) {
                        return call.handler.joinBody(call.arena, call.request);
                    }
                };
                break :blk observability.withSpan(self.observer, .debug, .join_handle, remoteParent(args.ctx), Call{ .handler = self, .arena = arena, .request = request }, Call.run);
            },
        };
        return switch (result) {
            .ok => |accepted| .{ .ok = try encodeAccept(arena, accepted) },
            .err => |e| switch (e) {
                .rejected => |reason| .{ .err = .{ .rejected = .{ .reason = encodeRejection(reason) } } },
                .request_error => |re| switch (re) {
                    .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                    .conflict => |reason| .{ .err = .{ .conflict = .{ .reason = reason } } },
                    .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                    .not_found, .resource_in_use, .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
                },
            },
        };
    }

    fn prepareBody(self: *Handler, arena: Allocator, args: Rpc.prepareCredential_args) Input(C.Credential) {
        const request_id = switch (requestId(args.ctx)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const credential = args.credential orelse return invalid(C.Credential, "credential", "missing");
        const tenant_id = switch (tenant("credential.tenant_id", credential.tenant_id)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const dev_eui = switch (eui("credential.dev_eui", credential.dev_eui)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const join_eui = switch (eui("credential.join_eui", credential.join_eui)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        return C.prepareCredential(self.db, arena, request_id, tenant_id, dev_eui, join_eui, credential.app_key);
    }

    pub fn prepareCredential(self: *Handler, arena: Allocator, args: Rpc.prepareCredential_args) !Result(idl.Credential, Rpc.prepareCredential_exception) {
        return switch (self.traced(args.ctx, arena, args, prepareBody)) {
            .ok => |credential| .{ .ok = try encodeCredential(arena, credential) },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .conflict => |reason| .{ .err = .{ .conflict = .{ .reason = reason } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .not_found, .resource_in_use, .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }

    fn activateBody(self: *Handler, arena: Allocator, args: Rpc.activateCredential_args) Input(C.Credential) {
        const a = switch (credentialArgs(args.ctx, args.tenant_id, args.dev_eui, args.credential_ref)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        return C.activateCredential(self.db, arena, a.request_id, a.tenant_id, a.dev_eui, a.credential_ref);
    }

    pub fn activateCredential(self: *Handler, arena: Allocator, args: Rpc.activateCredential_args) !Result(idl.Credential, Rpc.activateCredential_exception) {
        return switch (self.traced(args.ctx, arena, args, activateBody)) {
            .ok => |credential| .{ .ok = try encodeCredential(arena, credential) },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .not_found => .{ .err = .{ .not_found = missing(args.credential_ref) } },
                .conflict => |reason| .{ .err = .{ .conflict = .{ .reason = reason } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .resource_in_use, .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }

    fn deleteBody(self: *Handler, arena: Allocator, args: Rpc.deleteCredential_args) Input(void) {
        const a = switch (credentialArgs(args.ctx, args.tenant_id, args.dev_eui, args.credential_ref)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        return C.deleteCredential(self.db, arena, false, a.request_id, a.tenant_id, a.dev_eui, a.credential_ref);
    }

    pub fn deleteCredential(self: *Handler, arena: Allocator, args: Rpc.deleteCredential_args) !Result(void, Rpc.deleteCredential_exception) {
        return switch (self.traced(args.ctx, arena, args, deleteBody)) {
            .ok => .{ .ok = {} },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .not_found => .{ .err = .{ .not_found = missing(args.credential_ref) } },
                .conflict => |reason| .{ .err = .{ .conflict = .{ .reason = reason } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .resource_in_use => |ids| .{ .err = .{ .in_use = try dependents(arena, "join_accept_handoff", ids) } },
                .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }

    fn recordBody(self: *Handler, arena: Allocator, args: Rpc.recordHandoffOutcome_args) Input(idl.HandoffState) {
        _ = switch (requestId(args.ctx)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const input = args.outcome orelse return invalid(idl.HandoffState, "outcome", "missing");
        const tenant_id = switch (tenant("outcome.tenant_id", input.tenant_id)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const outcome: C.HandoffOutcome = switch (input.status) {
            .SUBMITTED => .submit,
            .ACCEPTED => .accept,
            .REJECTED => .reject,
            .TIMEOUT => .time_out,
            else => return invalid(idl.HandoffState, "outcome.status", "invalid_status"),
        };
        const recorded = switch (C.recordHandoffOutcome(self.db, arena, self.boot_id, self.clock, tenant_id, input.handoff_id, outcome, input.tx_ack_code)) {
            .ok => |r| r,
            .err => |e| return .{ .err = e },
        };
        return .{ .ok = .{
            .handoff_id = input.handoff_id,
            .status = switch (recorded.status) {
                .pending => |p| switch (p) {
                    .planned => .PLANNED,
                    .submitted => .SUBMITTED,
                },
                .accepted => .ACCEPTED,
                .rejected => .REJECTED,
                .timeout => .TIMEOUT,
            },
            .applied = recorded.applied,
        } };
    }

    pub fn recordHandoffOutcome(self: *Handler, arena: Allocator, args: Rpc.recordHandoffOutcome_args) !Result(idl.HandoffState, Rpc.recordHandoffOutcome_exception) {
        return switch (self.traced(args.ctx, arena, args, recordBody)) {
            .ok => |state| .{ .ok = state },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .not_found => .{ .err = .{ .not_found = .{ .resource = "join_accept_handoff", .id = if (args.outcome) |o| o.handoff_id else "" } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .conflict, .resource_in_use, .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }

    fn listBody(self: *Handler, arena: Allocator, args: Rpc.listPendingHandoffs_args) Input(C.Page) {
        _ = switch (requestId(args.ctx)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const page = args.page orelse return invalid(C.Page, "page", "missing");
        const limit: i64 = page.limit orelse 50;
        if (page.cursor) |cursor| if (cursor.len > 512) return invalid(C.Page, "page.cursor", "out_of_range");
        return C.listPending(self.db, arena, self.boot_id, self.clock.read(), limit, page.cursor);
    }

    pub fn listPendingHandoffs(self: *Handler, arena: Allocator, args: Rpc.listPendingHandoffs_args) !Result(idl.PendingHandoffPage, Rpc.listPendingHandoffs_exception) {
        return switch (self.traced(args.ctx, arena, args, listBody)) {
            .ok => |page| blk: {
                const handoffs = try arena.alloc(idl.PendingHandoff, page.handoffs.len);
                for (page.handoffs, handoffs) |h, *out| out.* = try encodePending(arena, h);
                break :blk .{ .ok = .{ .handoffs = handoffs, .next_cursor = page.next_cursor } };
            },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .not_found, .conflict, .resource_in_use, .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }

    pub fn health(self: *Handler, _: Allocator, args: Rpc.health_args) !Result(idl.JoinHealth, Rpc.health_exception) {
        switch (requestId(args.ctx)) {
            .ok => {},
            .err => |e| return switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                else => error.UnexpectedJoinServiceTransitionError,
            },
        }
        const state: idl.HealthState, const pending: ?i64 = switch (C.pendingCount(self.db)) {
            .ok => |count| .{ .OK, count },
            .err => .{ .DEGRADED, null },
        };
        return .{ .ok = .{
            .state = state,
            .storage = state,
            .server_time = Db.nowMs(),
            .monotonic_now_ms = self.clock.read(),
            .pending_handoffs = pending,
            .server_version = null,
        } };
    }

    fn setJoinEuiBody(self: *Handler, arena: Allocator, args: Rpc.setCredentialJoinEui_args) Input(C.Credential) {
        const a = switch (credentialArgs(args.ctx, args.tenant_id, args.dev_eui, args.credential_ref)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        const raw = args.join_eui orelse return invalid(C.Credential, "join_eui", "missing");
        const join_eui = switch (eui("join_eui", raw)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        return C.updateCredentialJoinEui(self.db, arena, a.request_id, a.tenant_id, a.dev_eui, a.credential_ref, join_eui);
    }

    pub fn setCredentialJoinEui(self: *Handler, arena: Allocator, args: Rpc.setCredentialJoinEui_args) !Result(idl.Credential, Rpc.setCredentialJoinEui_exception) {
        return switch (self.traced(args.ctx, arena, args, setJoinEuiBody)) {
            .ok => |credential| .{ .ok = try encodeCredential(arena, credential) },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .not_found => .{ .err = .{ .not_found = missing(args.credential_ref) } },
                .conflict => |reason| .{ .err = .{ .conflict = .{ .reason = reason } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .resource_in_use, .consumed_dev_nonces, .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }

    fn deleteDeviceBody(self: *Handler, arena: Allocator, args: Rpc.deleteDeviceCredential_args) Input(void) {
        const a = switch (credentialArgs(args.ctx, args.tenant_id, args.dev_eui, args.credential_ref)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
        return C.deleteCredential(self.db, arena, true, a.request_id, a.tenant_id, a.dev_eui, a.credential_ref);
    }

    pub fn deleteDeviceCredential(self: *Handler, arena: Allocator, args: Rpc.deleteDeviceCredential_args) !Result(void, Rpc.deleteDeviceCredential_exception) {
        return switch (self.traced(args.ctx, arena, args, deleteDeviceBody)) {
            .ok => .{ .ok = {} },
            .err => |e| switch (e) {
                .invalid_argument => |a| .{ .err = .{ .invalid = .{ .field = a.field, .reason = a.reason } } },
                .not_found => .{ .err = .{ .not_found = missing(args.credential_ref) } },
                .conflict => |reason| .{ .err = .{ .conflict = .{ .reason = reason } } },
                .unavailable => .{ .err = .{ .unavailable = storage_unavailable } },
                .resource_in_use => |ids| .{ .err = .{ .in_use = try dependents(arena, "join_accept_handoff", ids) } },
                .consumed_dev_nonces => .{ .err = .{ .in_use = try dependents(arena, "join_state", &.{args.dev_eui orelse ""}) } },
                .credential_not_active => error.UnexpectedJoinServiceTransitionError,
            },
        };
    }
};

pub const Dispatcher = Rpc.Dispatcher(Handler);

/// The JoinService dispatcher over `handler` (OCaml `dispatch`). The caller
/// keeps `handler` and the returned value alive while the transport uses
/// `dispatcher.dispatch()`.
pub fn dispatcher(limits: wire.Limits, handler: *Handler) Dispatcher {
    return .{ .limits = limits, .handler = handler };
}

// PORT STATUS
// source: lib/lns_join/service.ml (+ .mli)
// todos: 0    confidence: medium
// note: first-class handler module → `Handler` struct over the generated
//       synchronous `Dispatcher`; `failwith "unexpected …"` →
//       `error.UnexpectedJoinServiceTransitionError` (INTERNAL_ERROR)

// Port of `test/lns_join/service_test.ml`: the JoinService contract
// through `tagline-lns-join` (spawned like dune's `%{exe:...}`), and the
// handoff deadlines against an in-process dispatcher with a fixed clock.
const testing = std.testing;
const uv = @import("uv");
const transport = @import("../../../lib/thrift/transport.zig");
const uv_runtime = @import("uv").runtime;
const crypto = @import("lorawan").crypto;
const test_Db = @import("../../../lib/db/lns_storage.zig").Db;
const test_join = @import("../join.zig");
const test_C = test_join.Commissioning;
const Join = test_join.Join;
const test_Rpc = Join.JoinService;
const support = @import("test/support.zig");
const check = support.check;
const ok = support.ok;
const test_limits = wire.default_limits;
const T = transport.Error;
const test_tenant = "tenant-a";
const test_dev_eui = "87654321fedcba98";
const test_join_eui = "123456789abcdef0";
const Served = struct { env: *Env, client: *transport.Client, process: Process };

const executable: []const u8 = @import("lns_test_paths").lns_join_exe;

const app_key: [16]u8 = @splat(0x42);

/// One libuv loop with the real runtime clock.
const Env = struct {
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    rt: uv_runtime.Runtime = undefined,

    fn init(self: *Env) !void {
        self.loop = try uv.Loop.init(&self.loop_storage);
        try self.rt.init(self.loop);
    }

    fn turn(self: *Env) void {
        self.loop.run(.nowait) catch {};
        _ = self.rt.queue.drain();
    }

    /// Runs the loop until `done(ctx)` (ten seconds at most, like the
    /// OCaml `Timeout.seconds clock 10.`).
    fn spin(self: *Env, state: anytype, comptime done: fn (@TypeOf(state)) bool) !void {
        var i: usize = 0;
        while (!done(state)) : (i += 1) {
            if (i > 100_000) return error.TestTimeout;
            self.turn();
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
        }
    }

    fn settle(self: *Env) void {
        for (0..50) |_| {
            self.turn();
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
        }
    }

    fn deinit(self: *Env) void {
        self.rt.close(null);
        self.loop.run(.default) catch {};
        self.loop.close() catch {};
    }
};

/// The generated client's transport: runs the loop until the exchange
/// completes (the fiber's blocking `Thrift_eio.Client.call`).
const Sync = struct {
    env: *Env,
    client: *transport.Client,

    const Waiter = struct {
        exchange: transport.Client.Exchange,
        arena: Allocator,
        result: ?(Allocator.Error!wire.Result([]const u8, T)) = null,

        fn done(exchange: *transport.Client.Exchange, r: wire.Result([]const u8, T)) void {
            const w: *Waiter = @fieldParentPtr("exchange", exchange);
            w.result = switch (r) {
                .ok => |bytes| if (w.arena.dupe(u8, bytes)) |copy| .{ .ok = copy } else |e| e,
                .err => |e| .{ .err = e },
            };
        }

        fn finished(w: *const Waiter) bool {
            return w.result != null;
        }
    };

    pub fn call(self: Sync, a: Allocator, request: []const u8) Allocator.Error!wire.Result([]const u8, T) {
        var w: Waiter = .{ .exchange = .{ .request = request, .on_done = Waiter.done }, .arena = a };
        self.client.call(&w.exchange);
        self.env.spin(&w, Waiter.finished) catch return .{ .err = .timeout };
        return w.result.?;
    }
};

fn test_ctx(arena: Allocator, request_id: []const u8) !*const Join.RequestContext {
    const value = try arena.create(Join.RequestContext);
    value.* = .{ .request_id = request_id };
    return value;
}

fn box(arena: Allocator, value: anytype) !*const @TypeOf(value) {
    const p = try arena.create(@TypeOf(value));
    p.* = value;
    return p;
}

fn frame(arena: Allocator, nonce: u16) ![]const u8 {
    const key = try ok("fixture key", crypto.Key.ofString(&app_key));
    var message: [19]u8 = @splat(0);
    std.mem.writeInt(u64, message[1..9], 0x1234_5678_9abc_def0, .little);
    std.mem.writeInt(u64, message[9..17], 0x8765_4321_fedc_ba98, .little);
    std.mem.writeInt(u16, message[17..19], nonce, .little);
    const mic = try ok("fixture MIC", crypto.Join.requestMic(&key, &message));
    return std.mem.concat(arena, u8, &.{ &message, &mic });
}

/// The RPCs of the OCaml test over one connection.
const Calls = struct {
    arena: Allocator,
    sync: Sync,

    fn health(self: Calls) !Join.JoinHealth {
        return ok("health RPC", try test_Rpc.Client.health(T, self.arena, test_limits, self.sync, false, 1, .{ .ctx = try test_ctx(self.arena, "health") }));
    }

    fn prepare(self: Calls) !Join.Credential {
        return ok("prepare RPC", try test_Rpc.Client.prepareCredential(T, self.arena, test_limits, self.sync, false, 2, .{
            .ctx = try test_ctx(self.arena, "prepare"),
            .credential = try box(self.arena, Join.CredentialPrepare{ .tenant_id = test_tenant, .dev_eui = test_dev_eui, .join_eui = test_join_eui, .app_key = &app_key }),
        }));
    }

    fn activate(self: Calls, credential_ref: []const u8) !Join.Credential {
        return ok("activate RPC", try test_Rpc.Client.activateCredential(T, self.arena, test_limits, self.sync, false, 3, .{
            .ctx = try test_ctx(self.arena, "activate"),
            .tenant_id = test_tenant,
            .dev_eui = test_dev_eui,
            .credential_ref = credential_ref,
        }));
    }

    fn join(self: Calls, credential_ref: []const u8, deadline: i64, net_id: []const u8, nonce: u16) !wire.Result(Join.JoinAccepted, wire.Rpc.ClientError(test_Rpc.handleJoinRequest_exception, T)) {
        return test_Rpc.Client.handleJoinRequest(T, self.arena, test_limits, self.sync, false, 4, .{
            .ctx = try test_ctx(self.arena, "join"),
            .request = try box(self.arena, Join.JoinRequest{
                .tenant_id = test_tenant,
                .dev_eui = test_dev_eui,
                .join_eui = test_join_eui,
                .credential_ref = credential_ref,
                .phy_payload = try frame(self.arena, nonce),
                .rx1_plan = .{
                    .gateway_eui = "0000000000000003",
                    .concentrator_tmst = 5_000_000,
                    .station_timing = null,
                    .frequency_hz = 868_100_000,
                    .data_rate = "SF7BW125",
                    .coding_rate = "4/5",
                    .power_dbm = 16,
                    .deadline_monotonic_ms = deadline,
                },
                .allocation = .{ .net_id = net_id, .next_nwk_addr = nonce, .active_dev_addrs = &.{} },
                .correlation_id = try std.fmt.allocPrint(self.arena, "uplink-{d}", .{nonce}),
            }),
        });
    }

    fn pending(self: Calls, cursor: ?[]const u8, limit: ?i32) !wire.Result(Join.PendingHandoffPage, wire.Rpc.ClientError(test_Rpc.listPendingHandoffs_exception, T)) {
        return test_Rpc.Client.listPendingHandoffs(T, self.arena, test_limits, self.sync, false, 5, .{
            .ctx = try test_ctx(self.arena, "pending"),
            .page = try box(self.arena, Join.PageRequest{ .limit = limit, .cursor = cursor }),
        });
    }

    fn outcome(self: Calls, tenant_id: []const u8, tx_ack_code: ?[]const u8, handoff_id: []const u8, status: Join.HandoffStatus) !wire.Result(Join.HandoffState, wire.Rpc.ClientError(test_Rpc.recordHandoffOutcome_exception, T)) {
        return test_Rpc.Client.recordHandoffOutcome(T, self.arena, test_limits, self.sync, false, 7, .{
            .ctx = try test_ctx(self.arena, "outcome"),
            .outcome = try box(self.arena, Join.HandoffOutcome{ .tenant_id = tenant_id, .handoff_id = handoff_id, .status = status, .tx_ack_code = tx_ack_code }),
        });
    }

    fn expectOutcome(self: Calls, tx_ack_code: ?[]const u8, id: []const u8, reported: Join.HandoffStatus, expected: Join.HandoffStatus, applied: bool) !void {
        const state = try ok("record outcome RPC", try self.outcome(test_tenant, tx_ack_code, id, reported));
        try check("outcome returns the stored state and applied flag", std.mem.eql(u8, state.handoff_id, id) and state.status == expected and state.applied == applied);
    }

    fn deleteCredential(self: Calls, credential_ref: []const u8) !wire.Result(void, wire.Rpc.ClientError(test_Rpc.deleteCredential_exception, T)) {
        return test_Rpc.Client.deleteCredential(T, self.arena, test_limits, self.sync, false, 6, .{
            .ctx = try test_ctx(self.arena, "delete"),
            .tenant_id = test_tenant,
            .dev_eui = test_dev_eui,
            .credential_ref = credential_ref,
        });
    }
};

fn oneHandoff(page: Join.PendingHandoffPage) !Join.PendingHandoff {
    if (page.handoffs.len != 1) return error.ExpectedOneHandoff;
    return page.handoffs[0];
}

// ------------------------------------------------------------ processes

const Process = struct {
    pid: std.c.pid_t,

    /// fork + execve; everything the child touches is prepared first.
    fn spawn(argv: [*:null]const ?[*:0]const u8, quiet: bool) !Process {
        const pid = std.c.fork();
        if (pid < 0) return error.Fork;
        if (pid == 0) {
            if (quiet) {
                const fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
                if (fd >= 0) _ = std.c.dup2(fd, std.posix.STDERR_FILENO);
            }
            _ = std.c.execve(argv[0].?, argv, std.c.environ);
            std.c._exit(127);
        }
        return .{ .pid = pid };
    }

    fn exitCode(status: c_int) ?u8 {
        const s: u32 = @bitCast(status);
        return if (s & 0x7f == 0) @intCast((s >> 8) & 0xff) else null;
    }

    /// `Eio.Process.await`: the exit code, or null when signalled.
    fn wait(self: Process) ?u8 {
        var status: c_int = 0;
        while (std.c.waitpid(self.pid, &status, 0) < 0) {}
        return exitCode(status);
    }

    fn exited(self: Process) bool {
        var status: c_int = 0;
        return std.c.waitpid(self.pid, &status, std.c.W.NOHANG) == self.pid;
    }
};

fn permissions(path: [*:0]const u8) ?u32 {
    const linux = std.os.linux;
    var buf: linux.Statx = undefined;
    if (std.c.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &buf) != 0) return null;
    return buf.mode & 0o777;
}

const Paths = struct {
    tmp: support.TempPath = .{},
    socket: [:0]const u8 = "",
    argv: [6:null]?[*:0]const u8 = @splat(null),

    fn init(self: *Paths, arena: Allocator) !void {
        try self.tmp.init("service");
        self.socket = try std.fmt.allocPrintSentinel(arena, "{s}/join.sock", .{self.tmp.dir}, 0);
        const exe = try arena.dupeSentinel(u8, executable, 0);
        self.argv = .{ exe, "--socket", self.socket, "--db", self.tmp.path, null };
    }

    fn deinit(self: *Paths) void {
        _ = std.c.unlink(self.socket);
        self.tmp.deinit();
    }
};

/// OCaml `with_server`: spawn, wait for the 0600 socket, connect, run
/// `body`, then SIGTERM with the connection still open.
fn withServer(arena: Allocator, env: *Env, paths: *const Paths, body_ctx: anytype, comptime body: anytype) !void {
    const process = try Process.spawn(&paths.argv, false);
    var waited: usize = 0;
    while (permissions(paths.socket) != 0o600) : (waited += 1) {
        if (process.exited()) return error.JoinServiceExitedBeforeBindingItsSocket;
        if (waited > 10_000) {
            _ = std.c.kill(process.pid, std.posix.SIG.KILL);
            _ = process.wait();
            return error.TestTimeout;
        }
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
    }
    const client = try transport.Client.connect(testing.allocator, env.loop, env.rt.clock(), paths.socket, .{ .limits = test_limits, .timeout_ns = 10 * std.time.ns_per_s });
    const calls: Calls = .{ .arena = arena, .sync = .{ .env = env, .client = client } };
    const result = body(body_ctx, calls);
    // Leave the RPC connection open when sending SIGTERM.
    _ = std.c.kill(process.pid, std.posix.SIG.TERM);
    const code = process.wait();
    client.destroy();
    env.settle();
    try result;
    try check("join service exits cleanly", code != null and code.? == 0);
    try check("SIGTERM removes the socket", permissions(paths.socket) == null);
}

fn markNonReplayable(path: []const u8, expired: []const u8, previous_boot: []const u8) !void {
    var db = try support.openSql(path);
    defer db.close();
    try db.run("UPDATE join_accept_handoffs SET deadline_monotonic_ms = 1 WHERE " ++
        "tenant_id = ? AND id = ?", &.{ test_Db.text(test_tenant), test_Db.text(expired) });
    try db.run("UPDATE join_accept_handoffs SET boot_id = 'previous-boot' WHERE " ++
        "tenant_id = ? AND id = ?", &.{ test_Db.text(test_tenant), test_Db.text(previous_boot) });
}

fn isRejected(result: anytype, reason: Join.JoinRejectReason) bool {
    return result == .err and result.err == .declared and result.err.declared == .rejected and result.err.declared.rejected.reason == reason;
}

fn sameAccept(a: Join.JoinAccepted, b: Join.JoinAccepted) bool {
    const eq = std.mem.eql;
    return eq(u8, a.phy_payload, b.phy_payload) and eq(u8, a.activation_id, b.activation_id) and
        eq(u8, a.dev_addr, b.dev_addr) and eq(u8, a.nwk_s_key, b.nwk_s_key) and eq(u8, a.app_s_key, b.app_s_key) and
        eq(u8, a.handoff_id, b.handoff_id) and a.next_nwk_addr == b.next_nwk_addr and a.replayed == b.replayed;
}

const First = struct {
    credential_ref: []const u8 = "",
    deadline: i64 = 0,
    first: Join.JoinAccepted = undefined,
    second: Join.JoinAccepted = undefined,
    expired: Join.JoinAccepted = undefined,
    previous_boot: Join.JoinAccepted = undefined,
    cursor: []const u8 = "",
    db_path: [:0]const u8 = "",

    fn accept(self: *First, calls: Calls, net_id: []const u8, offset: i64, nonce: u16) !Join.JoinAccepted {
        return ok("join RPC", try calls.join(self.credential_ref, self.deadline + offset, net_id, nonce));
    }

    fn run(self: *First, calls: Calls) !void {
        const health = try calls.health();
        try check("healthy empty database", health.state == .OK and health.storage == .OK and health.server_time > 0 and
            health.monotonic_now_ms > 0 and health.pending_handoffs != null and health.pending_handoffs.? == 0);
        try check("database permissions", permissions(self.db_path) == 0o600);
        self.deadline = health.monotonic_now_ms + 60_000;
        const prepared = try calls.prepare();
        self.credential_ref = prepared.credential_ref;
        try check("prepare returns metadata", prepared.state == .PREPARED);
        try check("prepared credentials cannot join", isRejected(try calls.join(self.credential_ref, self.deadline, "000000", 2), .CREDENTIAL_NOT_ACTIVE));
        try check("activated credential", (try calls.activate(self.credential_ref)).state == .ACTIVE);
        self.expired = try self.accept(calls, "000000", 2, 2);
        self.previous_boot = try self.accept(calls, "000000", 3, 3);
        self.first = try self.accept(calls, "8e1381", 0, 4);
        const key = try ok("fixture key", crypto.Key.ofString(&app_key));
        const expected = try ok("fixture session keys", crypto.Join.deriveSessionKeys(&key, 3, 0x8e1381, 4));
        try check("service derives keys with the configured NetID", std.mem.eql(u8, self.first.nwk_s_key, expected.nwk_s_key.unsafeBytes()) and
            std.mem.eql(u8, self.first.app_s_key, expected.app_s_key.unsafeBytes()));
        self.second = try self.accept(calls, "000000", 1, 5);
        const page = try ok("first pending page", try calls.pending(null, 1));
        try check("pending sorted by deadline", std.mem.eql(u8, (try oneHandoff(page)).handoff_id, self.first.handoff_id));
        self.cursor = page.next_cursor orelse return error.MissingCursor;
    }

    fn restart(self: *First, calls: Calls) !void {
        try check("startup expires old and previous-boot handoffs", (try calls.health()).pending_handoffs == 2);
        try calls.expectOutcome(null, self.expired.handoff_id, .SUBMITTED, .TIMEOUT, false);
        try calls.expectOutcome(null, self.previous_boot.handoff_id, .REJECTED, .TIMEOUT, false);
        const page = try ok("pending handoffs after restart", try calls.pending(null, null));
        try check("pending list excludes expired and previous-boot rows", page.handoffs.len == 2 and
            std.mem.eql(u8, page.handoffs[0].handoff_id, self.first.handoff_id) and
            std.mem.eql(u8, page.handoffs[1].handoff_id, self.second.handoff_id) and page.next_cursor == null);
        const resumed = try ok("cursor survives service restart", try calls.pending(self.cursor, 1));
        const handoff = try oneHandoff(resumed);
        try check("handoff retains the frame and RX1 plan", std.mem.eql(u8, handoff.handoff_id, self.second.handoff_id) and
            std.mem.eql(u8, handoff.phy_payload, self.second.phy_payload) and
            std.mem.eql(u8, handoff.activation_id, self.second.activation_id) and
            std.mem.eql(u8, handoff.tenant_id, test_tenant) and
            handoff.rx1_plan.deadline_monotonic_ms == self.deadline + 1 and
            handoff.status == .PLANNED and resumed.next_cursor == null);
        const tampered = try calls.pending(try std.mem.concat(calls.arena, u8, &.{ self.cursor, "x" }), 1);
        try check("tampered cursor is rejected", tampered == .err and tampered.err == .declared and tampered.err.declared == .invalid and
            std.mem.eql(u8, tampered.err.declared.invalid.field, "page.cursor"));
        try check("lower nonce is rejected after restart", isRejected(try calls.join(self.credential_ref, self.deadline, "000000", 4), .DEV_NONCE_NOT_INCREASING));
        var replay = try ok("duplicate join after restart", try calls.join(self.credential_ref, self.deadline, "000000", 5));
        const replayed = replay.replayed;
        replay.replayed = false;
        try check("duplicate keeps the committed reply", replayed and sameAccept(replay, self.second));
        const blocked = try calls.deleteCredential(self.credential_ref);
        try check("pending handoffs block deletion", blocked == .err and blocked.err == .declared and blocked.err.declared == .in_use and
            for (blocked.err.declared.in_use.dependents) |r| {
                if (std.mem.eql(u8, r.id, self.first.handoff_id)) break true;
            } else false);
        try calls.expectOutcome(null, self.first.handoff_id, .SUBMITTED, .SUBMITTED, true);
        try calls.expectOutcome("NONE", self.first.handoff_id, .ACCEPTED, .ACCEPTED, true);
        try calls.expectOutcome(null, self.second.handoff_id, .REJECTED, .REJECTED, true);
    }

    fn terminal(self: *First, calls: Calls) !void {
        try check("terminal outcomes survive restart", (try calls.health()).pending_handoffs == 0);
        try calls.expectOutcome("TOO_LATE", self.first.handoff_id, .REJECTED, .ACCEPTED, false);
        try calls.expectOutcome(null, self.second.handoff_id, .TIMEOUT, .REJECTED, false);
        try ok("terminal handoffs release credential deletion", try calls.deleteCredential(self.credential_ref));
    }
};

test "lns_join service: tagline-lns-join process" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: Paths = .{};
    try paths.init(arena);
    defer paths.deinit();
    var env: Env = .{};
    try env.init();
    defer env.deinit();

    _ = std.c.chmod(paths.tmp.dir.ptr, 0o750);
    const refused = try Process.spawn(&paths.argv, true);
    const code = refused.wait();
    try check("refuse a non-private directory", code != null and code.? != 0);
    try check("database open did not change socket directory mode", permissions(paths.tmp.dir.ptr) == 0o750);
    _ = std.c.chmod(paths.tmp.dir.ptr, 0o700);

    var state: First = .{ .db_path = paths.tmp.path };
    try withServer(arena, &env, &paths, &state, First.run);
    try markNonReplayable(paths.tmp.path, state.expired.handoff_id, state.previous_boot.handoff_id);
    try withServer(arena, &env, &paths, &state, First.restart);
    try withServer(arena, &env, &paths, &state, First.terminal);
}

// ------------------------------------------------------------ deadlines

fn onServerDone(_: *transport.Server) void {}

test "lns_join service: handoff deadlines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: Paths = .{};
    try paths.init(arena);
    defer paths.deinit();
    var env: Env = .{};
    try env.init();
    defer env.deinit();

    var db = try support.openDb(paths.tmp.path);
    defer db.close();
    var now: i64 = 100;
    const boot_id = "test-boot";
    var handler: test_join.Service.Handler = .{ .observer = observability.noop, .boot_id = boot_id, .clock = test_C.Clock.fixed(&now), .db = &db };
    const test_dispatcher = test_join.Service.dispatcher(test_limits, &handler);
    const sync = test_dispatcher.dispatch();
    const listener = try transport.listenUnix(testing.allocator, env.loop, paths.socket, 4);
    const server = try transport.Server.start(testing.allocator, env.loop, env.rt.clock(), .{ .limits = test_limits }, listener, .fromSync(&sync));
    defer {
        server.cancel(onServerDone);
        listener.close(null);
        env.settle();
    }
    const client = try transport.Client.connect(testing.allocator, env.loop, env.rt.clock(), paths.socket, .{ .limits = test_limits });
    defer {
        client.destroy();
        env.settle();
    }
    const calls: Calls = .{ .arena = arena, .sync = .{ .env = &env, .client = client } };

    const credential_ref = (try calls.prepare()).credential_ref;
    _ = try calls.activate(credential_ref);
    const deadline: i64 = 1_000;
    var ids: [4][]const u8 = undefined;
    for (&ids, 1..) |*id, nonce| id.* = (try ok("join RPC", try calls.join(credential_ref, deadline, "000000", @intCast(nonce)))).handoff_id;
    const planned, const submitted, const unanswered, const reported_timeout = ids;

    const foreign = try calls.outcome("tenant-b", null, planned, .SUBMITTED);
    try check("another tenant cannot mutate the handoff", foreign == .err and foreign.err == .declared and foreign.err.declared == .not_found);
    const not_outcome = try calls.outcome(test_tenant, null, planned, .PLANNED);
    try check("PLANNED is not an outcome", not_outcome == .err and not_outcome.err == .declared and not_outcome.err.declared == .invalid and
        std.mem.eql(u8, not_outcome.err.declared.invalid.field, "outcome.status"));
    const with_code = try calls.outcome(test_tenant, "NONE", submitted, .SUBMITTED);
    try check("submission cannot carry a TX_ACK code", with_code == .err and with_code.err == .declared and with_code.err.declared == .invalid and
        std.mem.eql(u8, with_code.err.declared.invalid.field, "outcome.tx_ack_code"));
    try calls.expectOutcome(null, reported_timeout, .TIMEOUT, .TIMEOUT, true);
    try calls.expectOutcome(null, reported_timeout, .TIMEOUT, .TIMEOUT, false);
    try calls.expectOutcome(null, planned, .ACCEPTED, .PLANNED, false);
    now = deadline - 1;
    try calls.expectOutcome(null, submitted, .SUBMITTED, .SUBMITTED, true);
    try calls.expectOutcome(null, submitted, .SUBMITTED, .SUBMITTED, false);
    try calls.expectOutcome(null, unanswered, .SUBMITTED, .SUBMITTED, true);
    now = deadline;
    try calls.expectOutcome(null, planned, .SUBMITTED, .TIMEOUT, false);
    const page = try ok("pending page at transmit cutoff", try calls.pending(null, null));
    try check("submitted handoffs awaiting TX_ACK are no longer replayable", page.handoffs.len == 0);
    const ack_deadline = deadline + 5_100;
    now = ack_deadline - 1;
    try ok("expire handoffs", test_C.expireHandoffs(&db, boot_id, now));
    try check("submitted handoffs remain pending before correlation expiry", (try calls.health()).pending_handoffs == 2);
    try calls.expectOutcome("NONE", submitted, .ACCEPTED, .ACCEPTED, true);
    now = ack_deadline;
    try ok("expire handoffs", test_C.expireHandoffs(&db, boot_id, now));
    try check("unanswered submission expires at the correlation cutoff", (try calls.health()).pending_handoffs == 0);
    try calls.expectOutcome("NONE", unanswered, .ACCEPTED, .TIMEOUT, false);
}

// PORT STATUS
// source: test/lns_join/service_test.ml
// todos: 0    confidence: medium
// note: Eio processes → fork/execve + waitpid; the executable path comes
//       from the `lns_test_paths` build option (dune `%{exe:...}`); the
//       blocking client call → `Sync`, which runs the loop until the reply
