const std = @import("std");
const sdk_build = @import("tagline_js_sdk");

/// The built-in modules written in JavaScript, by import name, with their
/// sources relative to this package. Add a module here only.
pub const builtin_modules = [_]struct { []const u8, []const u8 }{
    .{ "tagline:http", "src/js/http.js" },
    .{ "tagline:crypto", "src/js/crypto.js" },
    .{ "tagline:html", "src/js/html.js" },
    .{ "tagline:htmx", "src/js/htmx.js" },
    .{ "tagline:redux", "src/js/redux.js" },
    // Underscore.js, vendored unchanged; see src/js/vendor/underscore/README.md.
    .{ "tagline:underscore", "src/js/vendor/underscore/underscore-esm.js" },
    // mustache.js and marked, vendored unchanged; see their README.md files.
    .{ "tagline:mustache", "src/js/vendor/mustache/mustache.mjs" },
    .{ "tagline:marked", "src/js/vendor/marked/marked.esm.js" },
};

/// The built-in modules of the LNS SDK, by import name, with their files in
/// the package of `sdk/js`. Add a module here only.
const sdk_modules = [_]struct { []const u8, []const u8 }{
    .{ "tagline:lns", "index.js" },
    .{ "tagline:lns/client", "client.js" },
    .{ "tagline:lns/context", "context.js" },
    .{ "tagline:lns/contract", "contract.js" },
    .{ "tagline:lns/errors", "errors.js" },
    .{ "tagline:lns/pagination", "pagination.js" },
    .{ "tagline:lns/payload", "payload.js" },
    .{ "tagline:lns/streaming", "streaming.js" },
    // Platform admin SDK; the runtime restricts it to the reserved _default tenant.
    .{ "tagline:lns-admin", "admin.js" },
    .{ "tagline:lns-admin/contract", "admin-contract.js" },
    .{ "tagline:sdk-admin", "admin.js" },
};

/// The SDK files whose place the runtime's own modules take.
const sdk_host_modules = [_]struct { []const u8, []const u8 }{
    .{ "tagline:crypto", "random.js" },
    .{ "tagline:lns/rpc", "rpc.js" },
    .{ "tagline:lns/admin-rpc", "admin-rpc.js" },
};

/// Compile the built-in modules to QuickJS bytecode with a tool built for
/// this machine, and give `functions` the result as the `builtin_modules`
/// import. `package` is this package's directory; `quickjs_host` is the
/// quickjs package built for `b.graph.host`, and `sdk` the `sdk/js` package.
/// The root build calls this too.
pub fn addBuiltinModules(b: *std.Build, functions: *std.Build.Module, package: std.Build.LazyPath, quickjs_host: *std.Build.Dependency, sdk: *std.Build.Dependency) void {
    const tool = b.addExecutable(.{
        .name = "compile-modules",
        .root_module = b.createModule(.{
            .root_source_file = package.path(b, "tools/compile_modules.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    tool.root_module.addImport("quickjs", quickjs_host.module("quickjs"));
    tool.root_module.linkLibrary(quickjs_host.artifact("quickjs"));
    const run = b.addRunArtifact(tool);
    const out_dir = run.addOutputDirectoryArg("builtin_modules");
    // Built-in modules import each other by module name, not by file.
    for (sdk_modules ++ sdk_host_modules) |module| run.addArg(b.fmt("--import=./{s}={s}", .{ module[1], module[0] }));
    for (builtin_modules) |module| {
        run.addPrefixedFileArg(b.fmt("{s}=", .{module[0]}), package.path(b, module[1]));
    }
    const sdk_files = sdk_build.modules(b, sdk);
    for (sdk_modules) |module| {
        run.addPrefixedFileArg(b.fmt("{s}=", .{module[0]}), sdk_files.path(b, module[1]));
    }
    functions.addImport("builtin_modules", b.createModule(.{ .root_source_file = out_dir.path(b, "modules.zig") }));
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const quickjs_dep = b.dependency("quickjs", .{ .target = target, .optimize = optimize });
    const kvstore_dep = b.dependency("kvstore", .{ .target = target, .optimize = optimize });
    const quickjs = quickjs_dep.module("quickjs");
    const quickjs_lib = quickjs_dep.artifact("quickjs");
    const kvstore = kvstore_dep.module("kvstore");
    const sqlite_lib = kvstore_dep.artifact("sqlite3");
    // The sandbox starts and confines processes through the os package.
    const os = b.dependency("os", .{ .target = target, .optimize = optimize }).module("os");

    const functions = b.addModule("functions", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    functions.addImport("quickjs", quickjs);
    functions.addImport("kvstore", kvstore);
    functions.addImport("os", os);
    const quickjs_host = b.dependency("quickjs", .{ .target = b.graph.host, .optimize = .ReleaseSafe });
    const sdk = b.dependency("tagline_js_sdk", .{});
    addBuiltinModules(b, functions, b.path("."), quickjs_host, sdk);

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
    tests.root_module.addImport("os", os);
    addBuiltinModules(b, tests.root_module, b.path("."), quickjs_host, sdk);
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
