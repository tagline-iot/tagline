//! Tenant secret endpoints, for functions that read them with
//! `tagline:secrets` (granted per function in the manifest).
//!
//!     PUT    /api/secrets/:tenant/:name    {"value": "..."}; creates the tenant if needed
//!     GET    /api/secrets/:tenant          names and update times, never values
//!     DELETE /api/secrets/:tenant/:name
//!
//! There is no endpoint that returns a value: only functions read them.

const std = @import("std");
const functions = @import("functions");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const service_mod = @import("../../functions/service.zig");

const Context = context_mod.Context;

/// The JSON body: the value, escaped, and a little framing.
pub const max_body_bytes = 2 * functions.runtime.max_secret_value_bytes + 64;

fn service(ctx: *Context) ?*service_mod.Service {
    return ctx.services.functions;
}

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

const Body = struct { value: []const u8 };

pub fn put(ctx: *Context) !void {
    const secrets = service(ctx) orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const name = ctx.param("name") orelse return error.BadRequest;
    if (ctx.req.body.len > max_body_bytes) return fail(ctx, .bad_request, "invalid_secret", "the body is too large");
    const parsed = std.json.parseFromSlice(Body, ctx.allocator, ctx.req.body, .{}) catch
        return fail(ctx, .bad_request, "invalid_secret", "expected {\"value\": \"...\"}");
    defer parsed.deinit();
    const created = secrets.putSecret(tenant, name, parsed.value.value) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.InvalidSecretName => fail(ctx, .bad_request, "invalid_name", "secret names are 1-64 of A-Z a-z 0-9 _ - . starting with a letter or digit"),
        error.InvalidSecretValue => fail(ctx, .bad_request, "invalid_secret", "the value must be non-empty UTF-8 text of at most 16 KiB"),
        else => err,
    };
    try ctx.res.setJsonStatus(if (created) .created else .ok, .{ .tenant = tenant, .name = name, .created = created });
}

pub fn list(ctx: *Context) !void {
    const secrets = service(ctx) orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const infos = try secrets.listSecrets(ctx.allocator, tenant);
    defer service_mod.freeSecretInfos(ctx.allocator, infos);
    const Item = struct { name: []const u8, createdAtMs: i64, updatedAtMs: i64 };
    const items = try ctx.allocator.alloc(Item, infos.len);
    defer ctx.allocator.free(items);
    for (infos, items) |info, *item| item.* = .{ .name = info.name, .createdAtMs = info.created_at_ms, .updatedAtMs = info.updated_at_ms };
    try ctx.res.setJson(.{ .tenant = tenant, .secrets = items });
}

pub fn delete(ctx: *Context) !void {
    const secrets = service(ctx) orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const name = ctx.param("name") orelse return error.BadRequest;
    secrets.deleteSecret(tenant, name) catch |err| return switch (err) {
        error.SecretNotFound => fail(ctx, .not_found, "secret_not_found", "no such secret"),
        else => err,
    };
    ctx.res.setText(.no_content, "");
}
