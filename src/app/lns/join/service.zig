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
const Result = @import("../../../lib/result.zig").Result;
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
