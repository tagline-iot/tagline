const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    _ = b.addModule("thrift", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The code generator runs during the build, so it is built for this
    // machine.
    const thrift_gen = b.addExecutable(.{
        .name = "thrift_gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gen_main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(thrift_gen);

    // Exported so that a parent build can run these tests too.
    const tests_module = b.addModule("thrift_tests", .{
        .root_source_file = b.path("src/test_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const fixtures = runGenerator(b, thrift_gen, &.{
        b.path("src/gen/test/sample.thrift"),
        b.path("src/gen/test/common.thrift"),
    });
    tests_module.addAnonymousImport("thrift_gen_sample", .{ .root_source_file = fixtures.path(b, "sample.zig") });
    tests_module.addAnonymousImport("thrift_gen_common", .{ .root_source_file = fixtures.path(b, "common.zig") });

    const tests = b.addTest(.{ .root_module = tests_module });
    const test_step = b.step("test", "Run the wire format, IDL and generator tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// Generate Zig code from IDL files, for the build of a project that depends
/// on this package. The returned directory holds one `<name>.zig` for each
/// `<name>.thrift`. List included files too: only listed files get code, and
/// the build watches only listed files for changes.
///
///     const thrift = b.dependency("thrift", .{ .target = target, .optimize = optimize });
///     const generated = @import("thrift").generate(b, thrift, &.{b.path("calculator.thrift")});
///     module.addAnonymousImport("calculator_idl", .{
///         .root_source_file = generated.path(b, "calculator.zig"),
///     });
pub fn generate(b: *std.Build, thrift: *std.Build.Dependency, files: []const std.Build.LazyPath) std.Build.LazyPath {
    return runGenerator(b, thrift.artifact("thrift_gen"), files);
}

fn runGenerator(b: *std.Build, thrift_gen: *std.Build.Step.Compile, files: []const std.Build.LazyPath) std.Build.LazyPath {
    const run = b.addRunArtifact(thrift_gen);
    run.addArgs(&.{ "zig", "--out" });
    const dir = run.addOutputDirectoryArg("thrift");
    for (files) |file| run.addFileArg(file);
    return dir;
}
