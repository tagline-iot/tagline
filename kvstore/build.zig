const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite_dep = b.dependency("sqlite", .{});
    const with_quickjs = b.option(bool, "with-quickjs", "Build QuickJS adapter and FFI tests") orelse true;

    const sqlite_lib = b.addLibrary(.{
        .name = "sqlite3",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    sqlite_lib.root_module.addCSourceFile(.{
        .file = sqlite_dep.path("sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_DQS=0",
        },
    });
    sqlite_lib.root_module.addIncludePath(sqlite_dep.path("."));

    const sqlite_c = b.addTranslateC(.{
        .root_source_file = sqlite_dep.path("sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_c.addIncludePath(sqlite_dep.path("."));

    const kvstore = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    kvstore.addImport("sqlite3_c", sqlite_c.createModule());

    const async_kvstore = b.createModule(.{
        .root_source_file = b.path("src/async.zig"),
        .target = target,
        .optimize = optimize,
    });
    async_kvstore.addImport("kvstore", kvstore);
    const test_step = b.step("test", "Run the kvstore tests (including QuickJS when enabled)");

    if (with_quickjs) {
        const quickjs_dep = b.dependency("quickjs", .{});
        const quickjs_runtime = b.createModule(.{
            .root_source_file = b.path("quickjs/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        quickjs_runtime.addIncludePath(quickjs_dep.path("."));

        const quickjs_lib = b.addLibrary(.{
            .name = "quickjs",
            .linkage = .static,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        quickjs_lib.root_module.addIncludePath(quickjs_dep.path("."));
        inline for (.{ "cutils.c", "dtoa.c", "libregexp.c", "libunicode.c", "quickjs.c" }) |source| {
            quickjs_lib.root_module.addCSourceFile(.{ .file = quickjs_dep.path(source), .flags = &.{"-D_GNU_SOURCE"} });
        }
        quickjs_lib.root_module.addCSourceFile(.{ .file = b.path("quickjs/src/cshim/quickjs_shim.c") });

        const quickjs_kvstore = b.createModule(.{
            .root_source_file = b.path("src/quickjs.zig"),
            .target = target,
            .optimize = optimize,
        });
        quickjs_kvstore.addImport("quickjs", quickjs_runtime);
        quickjs_kvstore.addImport("kvstore_async", async_kvstore);
        quickjs_kvstore.addImport("kvstore", kvstore);

        const quickjs_example_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/quickjs_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        quickjs_example_tests.root_module.addImport("quickjs", quickjs_runtime);
        quickjs_example_tests.root_module.addImport("kvstore_async", async_kvstore);
        quickjs_example_tests.root_module.addImport("kvstore_quickjs", quickjs_kvstore);
        const example_options = b.addOptions();
        example_options.addOption([]const u8, "script", b.build_root.handle.readFileAlloc(b.graph.io, "examples/storage.js", std.heap.page_allocator, .limited(64 * 1024)) catch @panic("unable to read QuickJS example"));
        quickjs_example_tests.root_module.addOptions("build_options", example_options);

        const quickjs_ffi_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("quickjs/src/root.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        quickjs_ffi_tests.root_module.addIncludePath(quickjs_dep.path("."));
        quickjs_ffi_tests.root_module.linkLibrary(quickjs_lib);
        const quickjs_ffi_test_step = b.step("quickjs-ffi-test", "Run standalone QuickJS FFI tests");
        quickjs_ffi_test_step.dependOn(&b.addRunArtifact(quickjs_ffi_tests).step);

        const quickjs_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/quickjs.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        quickjs_tests.root_module.addImport("quickjs", quickjs_runtime);
        quickjs_tests.root_module.addImport("kvstore_async", async_kvstore);
        quickjs_tests.root_module.addImport("kvstore", kvstore);
        quickjs_tests.root_module.linkLibrary(sqlite_lib);
        quickjs_tests.root_module.linkLibrary(quickjs_lib);
        test_step.dependOn(&b.addRunArtifact(quickjs_tests).step);
        const quickjs_test_step = b.step("quickjs-test", "Run the QuickJS binding tests");
        quickjs_test_step.dependOn(&b.addRunArtifact(quickjs_tests).step);
        quickjs_example_tests.root_module.linkLibrary(sqlite_lib);
        quickjs_example_tests.root_module.linkLibrary(quickjs_lib);
        const quickjs_example_step = b.step("quickjs-example-test", "Run the checked-in QuickJS storage example");
        quickjs_example_step.dependOn(&b.addRunArtifact(quickjs_example_tests).step);
    }

    const root_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    root_tests.root_module.addImport("kvstore", kvstore);
    root_tests.root_module.linkLibrary(sqlite_lib);

    test_step.dependOn(&b.addRunArtifact(root_tests).step);

    const lifecycle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    lifecycle_tests.root_module.addImport("sqlite3_c", sqlite_c.createModule());
    lifecycle_tests.root_module.linkLibrary(sqlite_lib);
    test_step.dependOn(&b.addRunArtifact(lifecycle_tests).step);

    const async_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/async_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    async_tests.root_module.addImport("kvstore_async", async_kvstore);
    async_tests.root_module.addImport("kvstore", kvstore);
    async_tests.root_module.linkLibrary(sqlite_lib);
    test_step.dependOn(&b.addRunArtifact(async_tests).step);
    const core_test_step = b.step("core-test", "Run kvstore core tests without QuickJS");
    core_test_step.dependOn(&b.addRunArtifact(root_tests).step);
    core_test_step.dependOn(&b.addRunArtifact(lifecycle_tests).step);
    core_test_step.dependOn(&b.addRunArtifact(async_tests).step);

    const recovery = b.addExecutable(.{
        .name = "kvstore-recovery-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/recovery_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    recovery.root_module.addImport("kvstore", kvstore);
    recovery.root_module.linkLibrary(sqlite_lib);
    const recovery_step = b.step("recovery-test", "Run crash/restart and WAL recovery checks");
    recovery_step.dependOn(&b.addRunArtifact(recovery).step);

    const benchmark = b.addExecutable(.{
        .name = "kvstore-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    benchmark.root_module.addImport("kvstore", kvstore);
    benchmark.root_module.linkLibrary(sqlite_lib);
    const benchmark_step = b.step("bench", "Run reproducible kvstore throughput and latency benchmark");
    const benchmark_run = b.addRunArtifact(benchmark);
    if (b.args) |args| benchmark_run.addArgs(args);
    benchmark_step.dependOn(&benchmark_run.step);
}
