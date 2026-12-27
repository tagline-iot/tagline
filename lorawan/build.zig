const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lorawan = b.addModule("lorawan", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lorawan.addImport("compat", b.dependency("compat", .{ .target = target, .optimize = optimize }).module("compat"));

    const tests = b.addTest(.{ .root_module = lorawan });
    const test_step = b.step("test", "Run the LoRaWAN protocol tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
