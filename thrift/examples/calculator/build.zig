const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const thrift = b.dependency("thrift", .{ .target = target, .optimize = optimize });
    const generated = @import("thrift").generate(b, thrift, &.{b.path("calculator.thrift")});

    const exe = b.addExecutable(.{
        .name = "calculator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("thrift", thrift.module("thrift"));
    exe.root_module.addAnonymousImport("calculator_idl", .{
        .root_source_file = generated.path(b, "calculator.zig"),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Start a server, call it over TCP, and stop");
    run_step.dependOn(&b.addRunArtifact(exe).step);
}
