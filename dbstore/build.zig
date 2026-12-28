const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite_dep = b.dependency("sqlite", .{});

    // The one SQLite build every tagline package links.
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
            "-DSQLITE_ENABLE_COLUMN_METADATA",
        },
    });
    sqlite_lib.root_module.addIncludePath(sqlite_dep.path("."));
    sqlite_lib.installHeader(sqlite_dep.path("sqlite3.h"), "sqlite3.h");
    b.installArtifact(sqlite_lib);

    const sqlite_c = b.addTranslateC(.{
        .root_source_file = sqlite_dep.path("sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_c.addIncludePath(sqlite_dep.path("."));
    // The translated header is private: only this package calls SQLite's C
    // API. Everything else uses the `dbstore` module.
    const sqlite_c_module = sqlite_c.createModule();

    const dbstore = b.addModule("dbstore", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dbstore.addImport("sqlite3_c", sqlite_c_module);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    tests.root_module.addImport("sqlite3_c", sqlite_c_module);
    tests.root_module.linkLibrary(sqlite_lib);
    const test_step = b.step("test", "Run the dbstore tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
