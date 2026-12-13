//! The built-in worker sources, chosen by the spec's source type.

const std = @import("std");
const source_mod = @import("source.zig");
const mqtt_mod = @import("mqtt_source.zig");
const cron_mod = @import("cron_source.zig");

pub const factory = source_mod.Factory{ .create = create };

fn create(_: ?*anyopaque, allocator: std.mem.Allocator, target: source_mod.Target) anyerror!source_mod.Source {
    return switch (target.spec.source) {
        .mqtt => |mqtt| (try mqtt_mod.MqttSource.create(allocator, target, mqtt)).source(),
        .cron => |cron| (try cron_mod.CronSource.create(allocator, cron, null)).source(),
    };
}

test {
    _ = mqtt_mod;
    _ = cron_mod;
}
