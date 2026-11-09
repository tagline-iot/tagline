const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite_dep = b.dependency("sqlite", .{});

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

    const smoke_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/smoke_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    smoke_tests.root_module.addImport("kvstore", kvstore);
    smoke_tests.root_module.linkLibrary(sqlite_lib);

    const test_step = b.step("test", "Run the standalone kvstore smoke test");
    test_step.dependOn(&b.addRunArtifact(smoke_tests).step);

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
}
