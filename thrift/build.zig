const std = @import("std");
const uv_build = @import("uv");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const openssl = b.option(bool, "openssl", "Build the TLS support on OpenSSL") orelse uv_build.detectOpenSSL(b);

    const deps = [_]std.Build.Module.Import{
        .{ .name = "compat", .module = b.dependency("compat", .{ .target = target, .optimize = optimize }).module("compat") },
        .{ .name = "os", .module = b.dependency("os", .{ .target = target, .optimize = optimize }).module("os") },
        .{ .name = "async", .module = b.dependency("async", .{ .target = target, .optimize = optimize }).module("async") },
        .{ .name = "uv", .module = b.dependency("uv", .{ .target = target, .optimize = optimize, .openssl = openssl }).module("uv") },
    };

    _ = b.addModule("thrift", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &deps,
    });

    // The code generator runs during the build, so it is built for this
    // machine. It needs neither libuv nor the transport.
    const thrift_gen = b.addExecutable(.{
        .name = "thrift_gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gen_main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    thrift_gen.root_module.addImport("compat", b.dependency("compat", .{ .target = b.graph.host, .optimize = .Debug }).module("compat"));
    b.installArtifact(thrift_gen);

    // Code generated from the test IDL.
    const fixture_run = b.addRunArtifact(thrift_gen);
    fixture_run.addArgs(&.{ "zig", "--out" });
    const fixtures = fixture_run.addOutputDirectoryArg("fixtures");
    fixture_run.addFileArg(b.path("src/gen/test/sample.thrift"));
    fixture_run.addFileArg(b.path("src/gen/test/common.thrift"));
    fixture_run.addFileArg(b.path("src/test/fixture.thrift"));

    // The generated Example service, for the Python interop oracle.
    const interop = b.addExecutable(.{
        .name = "thrift_interop_server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/interop_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &deps,
        }),
        .use_llvm = true,
    });
    interop.linker_allow_shlib_undefined = true;
    interop.allow_so_scripts = true;
    b.installArtifact(interop);

    // Exported so that the app's `zig build test` runs these tests too.
    const tests_module = b.addModule("thrift_tests", .{
        .root_source_file = b.path("src/test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &deps,
    });
    for ([_]*std.Build.Module{ interop.root_module, tests_module }) |module| {
        module.addAnonymousImport("thrift_gen_sample", .{ .root_source_file = fixtures.path(b, "sample.zig") });
        module.addAnonymousImport("thrift_gen_common", .{ .root_source_file = fixtures.path(b, "common.zig") });
    }
    tests_module.addAnonymousImport("thrift_transport_fixture", .{ .root_source_file = fixtures.path(b, "fixture.zig") });

    const tests = b.addTest(.{ .root_module = tests_module, .use_llvm = true });
    tests.linker_allow_shlib_undefined = true;
    tests.allow_so_scripts = true;
    const test_step = b.step("test", "Run the Thrift wire, transport, IDL and generator tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
