const std = @import("std");
const uv_build = @import("uv");
const thrift_build = @import("thrift");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const openssl = b.option(bool, "openssl", "Build the TLS support on OpenSSL") orelse uv_build.detectOpenSSL(b);

    const thrift = b.dependency("thrift", .{ .target = target, .optimize = optimize });
    const deps = [_]std.Build.Module.Import{
        .{ .name = "thrift", .module = thrift.module("thrift") },
        .{ .name = "os", .module = b.dependency("os", .{ .target = target, .optimize = optimize }).module("os") },
        .{ .name = "async", .module = b.dependency("async", .{ .target = target, .optimize = optimize }).module("async") },
        .{ .name = "uv", .module = b.dependency("uv", .{ .target = target, .optimize = optimize, .openssl = openssl }).module("uv") },
    };

    _ = b.addModule("thrift_uv", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &deps,
    });

    // The tests have their own root: they import code generated from the test
    // IDL. Exported so that the app's `zig build test` runs them too.
    const tests_module = b.addModule("thrift_uv_tests", .{
        .root_source_file = b.path("src/test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &deps,
    });
    const fixtures = thrift_build.generate(b, thrift, &.{b.path("src/test/fixture.thrift")});
    tests_module.addAnonymousImport("thrift_transport_fixture", .{ .root_source_file = fixtures.path(b, "fixture.zig") });

    const tests = b.addTest(.{ .root_module = tests_module, .use_llvm = true });
    tests.linker_allow_shlib_undefined = true;
    tests.allow_so_scripts = true;
    const test_step = b.step("test", "Run the transport tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
