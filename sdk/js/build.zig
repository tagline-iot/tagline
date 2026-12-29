const std = @import("std");

/// The IDL files of the public API, whose services become `Client`.
const api_files = [_][]const u8{ "common", "tenancy", "network", "devices", "applications", "traffic", "payloads", "system" };

/// Builds the package: the sources, and the contract modules generated from
/// the IDL in `idl/`. `zig build` installs it in the prefix.
pub fn build(b: *std.Build) void {
    const thrift = b.dependency("thrift", .{});
    const generator = b.addExecutable(.{
        .name = "generate-contract",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/generate.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    generator.root_module.addImport("thrift", thrift.module("thrift"));

    const api = b.addRunArtifact(generator);
    const api_contract = api.addOutputFileArg("contract.js");
    for (api_files) |name| api.addFileArg(b.path(b.fmt("../../idl/tagline/v1/{s}.thrift", .{name})));
    const admin = b.addRunArtifact(generator);
    const admin_contract = admin.addOutputFileArg("admin-contract.js");
    admin.addFileArg(b.path("../../idl/tagline/admin/v1/orchestrator.thrift"));

    const package = b.addNamedWriteFiles("package");
    for ([_][]const u8{ "package.json", "README.md" }) |file| _ = package.addCopyFile(b.path(file), file);
    _ = package.addCopyDirectory(b.path("src"), "src", .{});
    _ = package.addCopyFile(api_contract, "src/contract.js");
    _ = package.addCopyFile(admin_contract, "src/admin-contract.js");
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = package.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "",
    }).step);

    // The tests run on the built package, and compare it with the IDL.
    const node = b.option([]const u8, "node", "The Node.js executable of the tests") orelse "node";
    const tested = b.addWriteFiles();
    _ = tested.addCopyDirectory(package.getDirectory(), "", .{});
    _ = tested.addCopyDirectory(b.path("test"), "test", .{});
    _ = tested.addCopyDirectory(b.path("../../idl/tagline"), "idl", .{});
    const run_tests = b.addSystemCommand(&.{ node, "--test" });
    run_tests.setCwd(tested.getDirectory());
    run_tests.has_side_effects = true;
    b.step("test", "Run the SDK tests with Node.js").dependOn(&run_tests.step);
}

/// The modules of the built package, for the build of a project that embeds
/// them.
pub fn modules(b: *std.Build, sdk: *std.Build.Dependency) std.Build.LazyPath {
    return sdk.namedWriteFiles("package").getDirectory().path(b, "src");
}
