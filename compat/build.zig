const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const compat = b.addModule("compat", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const tests = b.addTest(.{ .root_module = compat });
    const test_step = b.step("test", "Run the shared helper tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
