const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const openssl = b.option(bool, "openssl", "Build the TLS support on OpenSSL") orelse detectOpenSSL(b);

    // The one libuv build, compiled from source.
    const libuv = b.dependency("libuv", .{ .target = target, .optimize = optimize }).artifact("uv");

    const uv_c = b.addTranslateC(.{
        .root_source_file = b.path("src/cshim/uv_translate.h"),
        .target = target,
        .optimize = optimize,
    });
    uv_c.addIncludePath(libuv.getEmittedIncludeTree());
    uv_c.addIncludePath(b.path("src/cshim"));
    const lw_uv_c = b.addTranslateC(.{
        .root_source_file = b.path("src/cshim/lw_uv.h"),
        .target = target,
        .optimize = optimize,
    });

    // The translated headers are private to this module. It brings the
    // libraries it needs with it: importing it is enough.
    const uv = b.addModule("uv", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    uv.addImport("uv_c", uv_c.createModule());
    uv.addImport("lw_uv_c", lw_uv_c.createModule());
    // `runtime` drives the async package's task queue from a loop.
    uv.addImport("async", b.dependency("async", .{ .target = target, .optimize = optimize }).module("async"));
    // System calls without a loop, such as ignoring SIGPIPE in the tests.
    uv.addImport("os", b.dependency("os", .{ .target = target, .optimize = optimize }).module("os"));
    uv.addIncludePath(b.path("src/cshim"));
    uv.addCMacro("TAGLINE_HAS_OPENSSL", if (openssl) "1" else "0");
    uv.addCSourceFile(.{ .file = b.path("src/cshim/lw_uv.c"), .flags = &.{} });
    uv.linkLibrary(libuv);
    if (openssl) {
        uv.linkSystemLibrary("ssl", .{});
        uv.linkSystemLibrary("crypto", .{});
    }

    const tests = b.addTest(.{ .root_module = uv, .use_llvm = true });
    tests.linker_allow_shlib_undefined = true;
    tests.allow_so_scripts = true;
    const test_step = b.step("test", "Run the libuv wrapper tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// Whether OpenSSL's headers and libraries are installed.
pub fn detectOpenSSL(b: *std.Build) bool {
    var exit_code: u8 = undefined;
    _ = b.runAllowFail(&.{ "pkg-config", "--exists", "openssl" }, &exit_code, .ignore) catch return false;
    return true;
}
