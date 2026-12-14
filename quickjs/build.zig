const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const quickjs_dep = b.dependency("quickjs", .{});
    // quickjs.c, quickjs.h and quickjs-opcode.h with this package's changes
    // (tools/patch_quickjs.zig, patches/*.diff). The patched directory comes
    // first on include paths; other headers resolve from upstream.
    const patcher = b.addExecutable(.{
        .name = "patch-quickjs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/patch_quickjs.zig"),
            .target = b.graph.host,
        }),
    });
    const patch = b.addRunArtifact(patcher);
    patch.addDirectoryArg(quickjs_dep.path("."));
    const patched = patch.addOutputDirectoryArg("quickjs");
    patch.addFileArg(b.path("patches/debugger-api.diff"));
    patch.addFileArg(b.path("patches/debugger-frames.diff"));
    patch.addFileArg(b.path("patches/debugger-catch.diff"));
    const kvstore_dep = b.dependency("kvstore", .{ .target = target, .optimize = optimize });
    const kvstore = kvstore_dep.module("kvstore");
    const async_kvstore = kvstore_dep.module("kvstore_async");
    const sqlite_lib = kvstore_dep.artifact("sqlite3");

    const quickjs_c = b.addTranslateC(.{
        .root_source_file = patched.path(b, "quickjs.h"),
        .target = target,
        .optimize = optimize,
    });
    quickjs_c.addIncludePath(patched);
    quickjs_c.addIncludePath(quickjs_dep.path("."));
    const quickjs_c_module = quickjs_c.createModule();

    const quickjs_runtime = b.addModule("quickjs", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    quickjs_runtime.addIncludePath(patched);
    quickjs_runtime.addIncludePath(quickjs_dep.path("."));
    quickjs_runtime.addImport("quickjs_c", quickjs_c_module);

    const quickjs_lib = b.addLibrary(.{
        .name = "quickjs",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            // Unoptimized QuickJS uses ~55 KB of native stack per JS call,
            // which makes the runtime stack limit meaningless in Debug.
            .optimize = if (optimize == .debug) .safe else optimize,
            .link_libc = true,
        }),
    });
    quickjs_lib.root_module.addIncludePath(patched);
    quickjs_lib.root_module.addIncludePath(quickjs_dep.path("."));
    inline for (.{ "dtoa.c", "libregexp.c", "libunicode.c" }) |source| {
        quickjs_lib.root_module.addCSourceFile(.{ .file = quickjs_dep.path(source), .flags = &.{"-D_GNU_SOURCE"} });
    }
    quickjs_lib.root_module.addCSourceFile(.{ .file = patched.path(b, "quickjs.c"), .flags = &.{"-D_GNU_SOURCE"} });
    quickjs_lib.root_module.addCSourceFile(.{ .file = b.path("src/cshim/quickjs_shim.c") });
    // Exported so dependents (the functions package, the app) link the same
    // engine build.
    b.installArtifact(quickjs_lib);

    const adapter = b.addModule("kvstore_quickjs", .{
        .root_source_file = b.path("src/kvstore.zig"),
        .target = target,
        .optimize = optimize,
    });
    adapter.addImport("quickjs", quickjs_runtime);
    adapter.addImport("kvstore_async", async_kvstore);
    adapter.addImport("kvstore", kvstore);

    const ffi_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    ffi_tests.root_module.addIncludePath(patched);
    ffi_tests.root_module.addIncludePath(quickjs_dep.path("."));
    ffi_tests.root_module.addImport("quickjs_c", quickjs_c_module);
    ffi_tests.root_module.linkLibrary(quickjs_lib);
    const ffi_run = b.addRunArtifact(ffi_tests);
    const ffi_step = b.step("quickjs-ffi-test", "Run standalone QuickJS FFI tests");
    ffi_step.dependOn(&ffi_run.step);

    const adapter_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/kvstore.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    adapter_tests.root_module.addImport("quickjs", quickjs_runtime);
    adapter_tests.root_module.addImport("kvstore_async", async_kvstore);
    adapter_tests.root_module.addImport("kvstore", kvstore);
    adapter_tests.root_module.linkLibrary(sqlite_lib);
    adapter_tests.root_module.linkLibrary(quickjs_lib);
    const adapter_run = b.addRunArtifact(adapter_tests);
    const adapter_step = b.step("quickjs-test", "Run QuickJS collection adapter tests");
    adapter_step.dependOn(&adapter_run.step);

    const patcher_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/patch_quickjs.zig"),
        .target = b.graph.host,
    }) });

    const test_step = b.step("test", "Run standalone FFI and QuickJS adapter tests");
    test_step.dependOn(&b.addRunArtifact(patcher_tests).step);
    test_step.dependOn(&ffi_run.step);
    test_step.dependOn(&adapter_run.step);

    const example_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/quickjs_test.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    example_tests.root_module.addImport("quickjs", quickjs_runtime);
    example_tests.root_module.addImport("kvstore_async", async_kvstore);
    example_tests.root_module.addImport("kvstore_quickjs", adapter);
    // Build scripts cannot read source files directly; embed the example via a generated module.
    const example_files = b.addWriteFiles();
    _ = example_files.addCopyFile(b.path("examples/storage.js"), "storage.js");
    const example_options = example_files.add("build_options.zig", "pub const script: []const u8 = @embedFile(\"storage.js\");\n");
    example_tests.root_module.addAnonymousImport("build_options", .{ .root_source_file = example_options });
    example_tests.root_module.linkLibrary(sqlite_lib);
    example_tests.root_module.linkLibrary(quickjs_lib);
    const example_step = b.step("quickjs-example-test", "Run the checked-in QuickJS storage example");
    example_step.dependOn(&b.addRunArtifact(example_tests).step);
}
