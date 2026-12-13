const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const quickjs_dep = b.dependency("quickjs", .{ .target = target, .optimize = optimize });
    const kvstore_dep = b.dependency("kvstore", .{ .target = target, .optimize = optimize });
    const quickjs = quickjs_dep.module("quickjs");
    const quickjs_lib = quickjs_dep.artifact("quickjs");
    const kvstore = kvstore_dep.module("kvstore");
    const sqlite_lib = kvstore_dep.artifact("sqlite3");

    const functions = b.addModule("functions", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    functions.addImport("quickjs", quickjs);
    functions.addImport("kvstore", kvstore);

    const cli = b.addExecutable(.{
        .name = "tagline-fn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    cli.root_module.addImport("functions", functions);
    cli.root_module.addImport("kvstore", kvstore);
    cli.root_module.linkLibrary(quickjs_lib);
    cli.root_module.linkLibrary(sqlite_lib);
    b.installArtifact(cli);

    const run_cli = b.addRunArtifact(cli);
    run_cli.addPassthruArgs();
    b.step("run", "Run tagline-fn; pass arguments after --").dependOn(&run_cli.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    tests.root_module.addImport("quickjs", quickjs);
    tests.root_module.addImport("kvstore", kvstore);
    tests.root_module.linkLibrary(quickjs_lib);
    tests.root_module.linkLibrary(sqlite_lib);
    // The sandbox tests execute tagline-fn, which hosts sandbox processes.
    const sandbox_options = b.addOptions();
    sandbox_options.addOptionPath("executable", cli.getEmittedBin());
    tests.root_module.addOptions("sandbox_options", sandbox_options);
    const test_step = b.step("test", "Run the functions runtime tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // The CLI's own tests (manifest flags, remote requests).
    const cli_tests = b.addTest(.{ .root_module = cli.root_module });
    test_step.dependOn(&b.addRunArtifact(cli_tests).step);
}
