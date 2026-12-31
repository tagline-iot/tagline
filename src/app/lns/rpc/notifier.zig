//! Change notifications from the management handlers to the runtime
//! (ADR-0006 §4: "durable database first, then worker notification").
//! Handlers never touch runtime state: they commit through `lns_store` and
//! then notify. A notification is a hint that cached state may be stale; a
//! lost one is harmless because the runtime reloads from SQLite. The runtime
//! provides the sink; tests record events. OCaml `lib/lns_rpc/notifier.ml`.

const std = @import("std");
const domain = @import("../domain.zig");
const log = @import("log.zig");

pub const Change = enum { created, updated, deleted };

pub const Target = union(enum) {
    tenant,
    network_policy: domain.ResourceId,
    area: domain.ResourceId,
    gateway: domain.Eui64,
    device: domain.Eui64,
    device_group: domain.ResourceId,
    device_profile: domain.ResourceId,
    application: domain.ResourceId,
};

pub const Event = union(enum) {
    /// Sent after the write committed.
    configuration_changed: struct { tenant: domain.TenantId, target: Target, change: Change },
    downlink_queued: struct { tenant: domain.TenantId, downlink_id: []const u8, device: domain.Eui64 },
    application_events_committed: struct { tenant: domain.TenantId },

    /// A stable text form for logs and tests, e.g.
    /// "acme gateway/0102030405060708 updated". Only identifiers.
    pub fn format(self: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .configuration_changed => |c| {
                try w.print("{s} ", .{c.tenant.toString()});
                switch (c.target) {
                    .tenant => try w.writeAll("tenant"),
                    .gateway, .device => |eui| {
                        const text = eui.toString();
                        try w.print("{s}/{s}", .{ @tagName(c.target), &text });
                    },
                    inline .network_policy, .area, .device_group, .device_profile, .application => |id, tag| try w.print("{s}/{s}", .{ @tagName(tag), id.toString() }),
                }
                try w.print(" {s}", .{@tagName(c.change)});
            },
            .downlink_queued => |d| {
                const device = d.device.toString();
                try w.print("{s} downlink/{s} {s} queued", .{ d.tenant.toString(), d.downlink_id, &device });
            },
            .application_events_committed => |e| try w.print("{s} application events committed", .{e.tenant.toString()}),
        }
    }
};

/// The sink must not block for long; it should enqueue and return. A sink
/// failure is logged (identifiers only) and dropped, because the write has
/// already committed.
pub const Notifier = struct {
    context: ?*anyopaque = null,
    sink: *const fn (?*anyopaque, Event) anyerror!void = drop,

    fn drop(_: ?*anyopaque, _: Event) anyerror!void {}

    /// Drops every event.
    pub const ignore: Notifier = .{};

    pub fn notify(self: Notifier, event: Event) void {
        self.sink(self.context, event) catch |e| {
            var buf: [256]u8 = undefined;
            log.warn("notification_dropped", std.fmt.bufPrint(&buf, "notification dropped: {f}", .{event}) catch "notification dropped");
            log.debug("notifier_exception", @errorName(e));
        };
    }
};

// PORT STATUS
// source: lib/lns_rpc/notifier.ml (+ .mli)
// todos: 0    confidence: high
// note: `make sink` → `Notifier{context, sink}`; `to_string` → `{f}`
//       formatting; OCaml re-raised fatal exceptions, Zig has none
