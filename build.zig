const std = @import("std");
const functions_build = @import("functions/build.zig");
const thrift_build = @import("thrift");
const uv_build = @import("uv");

pub fn build(b: *std.Build) void {
    const src_dir = b.option([]const u8, "src-dir", "Path to the source directory") orelse "src";
    const main_path = b.fmt("{s}/main.zig", .{src_dir});

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_filter = b.option([]const u8, "test-filter", "Filter unit tests by name");
    const acceptance_source = b.option([]const u8, "acceptance-source", "Generated acceptance test source") orelse "tmp/generated_acceptance.zig";
    const openssl = (b.option(bool, "openssl", "Enable native TLS when OpenSSL is available") orelse true) and uv_build.detectOpenSSL(b);

    // SQLite and its Zig wrapper come from the in-repo `dbstore` package,
    // which kvstore uses too. Only that package sees the SQLite headers.
    const dbstore_pkg = b.dependency("dbstore", .{ .target = target, .optimize = optimize });
    const sqlite_lib = dbstore_pkg.artifact("sqlite3");
    const dbstore = dbstore_pkg.module("dbstore");

    // libuv, its TCP/TLS shim and the Zig wrapper come from the in-repo `uv`
    // package. Only that package sees the libuv headers.
    const uv = b.dependency("uv", .{ .target = target, .optimize = optimize, .openssl = openssl }).module("uv");
    // The operating-system calls (processes, bare sockets, files, random
    // bytes), and the task queue, promises and streams `uv.runtime` drives.
    const os = b.dependency("os", .{ .target = target, .optimize = optimize }).module("os");
    const async_pkg = b.dependency("async", .{ .target = target, .optimize = optimize }).module("async");

    // The LoRaWAN protocol code, and the helpers it shares with the app.
    const lorawan = b.dependency("lorawan", .{ .target = target, .optimize = optimize }).module("lorawan");
    const compat = b.dependency("compat", .{ .target = target, .optimize = optimize }).module("compat");
    // The command-line parser of the executables.
    const argv = b.dependency("argv", .{ .target = target, .optimize = optimize }).module("argv");

    // The Thrift wire format and code generator, and its libuv transport.
    const thrift_pkg = b.dependency("thrift", .{ .target = target, .optimize = optimize });
    const thrift = thrift_pkg.module("thrift");
    const thrift_uv_pkg = b.dependency("thrift_uv", .{ .target = target, .optimize = optimize, .openssl = openssl });
    const thrift_uv = thrift_uv_pkg.module("thrift_uv");

    const kvstore = b.createModule(.{
        .root_source_file = b.path("kvstore/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    kvstore.addImport("dbstore", dbstore);

    // QuickJS comes from the in-repo `quickjs` package; the functions runtime
    // (ADR-0006) is compiled here against this build's kvstore module so the
    // app and the runtime share one kvstore and one SQLite.
    const quickjs_pkg = b.dependency("quickjs", .{ .target = target, .optimize = optimize });
    const quickjs_lib = quickjs_pkg.artifact("quickjs");
    const functions = b.createModule(.{
        .root_source_file = b.path("functions/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    functions.addImport("quickjs", quickjs_pkg.module("quickjs"));
    functions.addImport("kvstore", kvstore);
    functions.addImport("os", os);
    // Built-in JavaScript modules, precompiled to bytecode on this machine.
    functions_build.addBuiltinModules(b, functions, b.path("functions"), b.dependency("quickjs", .{ .target = b.graph.host, .optimize = .ReleaseSafe }), b.dependency("tagline_js_sdk", .{}));
    const native = NativeDeps{
        .sqlite_lib = sqlite_lib,
        .quickjs_lib = quickjs_lib,
        .dbstore = dbstore,
        .uv = uv,
        .os = os,
        .async_pkg = async_pkg,
        .lorawan = lorawan,
        .compat = compat,
        .argv = argv,
        .thrift = thrift,
        .thrift_uv = thrift_uv,
        .kvstore = kvstore,
        .functions = functions,
    };

    const exe = b.addExecutable(.{
        .name = "tagline",
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = main_path },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = true,
    });
    exe.linker_allow_shlib_undefined = true;
    exe.allow_so_scripts = true;
    configureNativeDeps(exe, native);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the LoRaWAN UDP bridge");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/test_root.zig", .{src_dir}) },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .use_llvm = true,
    });
    unit_tests.linker_allow_shlib_undefined = true;
    unit_tests.allow_so_scripts = true;
    configureNativeDeps(unit_tests, native);
    // Test-only OpenSSL fixtures for the Station transport tests.
    addTlsFixture(b, unit_tests.root_module, openssl);

    // The Zig code of the API contract (idl/), generated on every
    // build; `idl-gen` also writes it out for reading.
    const idl = generateIdl(b, thrift_pkg);
    for ([_]*std.Build.Module{ exe.root_module, unit_tests.root_module }) |m| addIdlImports(b, m, idl);
    const idl_gen_step = b.step("idl-gen", "Generate Zig code from the Thrift IDL into <prefix>/idl");
    idl_gen_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = idl,
        .install_dir = .prefix,
        .install_subdir = "idl",
    }).step);
    const thrift_gen_step = b.step("thrift-gen", "Build the Thrift IDL code generator");
    thrift_gen_step.dependOn(&b.addInstallArtifact(thrift_pkg.artifact("thrift_gen"), .{}).step);

    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run LoRaWAN server unit tests");
    test_step.dependOn(&run_unit_tests.step);
    // The tests of the packages that hold code of this app.
    for ([_]*std.Build.Module{ uv, os, async_pkg, lorawan, compat, argv, thrift_pkg.module("thrift_tests"), thrift_uv_pkg.module("thrift_uv_tests") }) |package| {
        const package_tests = b.addTest(.{
            .root_module = package,
            .filters = if (test_filter) |filter| &.{filter} else &.{},
            .use_llvm = true,
        });
        package_tests.linker_allow_shlib_undefined = true;
        package_tests.allow_so_scripts = true;
        test_step.dependOn(&b.addRunArtifact(package_tests).step);
    }
    {
        // `dbstore` links the SQLite library it wraps.
        const dbstore_tests = b.addTest(.{
            .root_module = dbstore,
            .filters = if (test_filter) |filter| &.{filter} else &.{},
            .use_llvm = true,
        });
        dbstore_tests.root_module.linkLibrary(sqlite_lib);
        test_step.dependOn(&b.addRunArtifact(dbstore_tests).step);
    }

    // OCaml LNS port (docs/lns-port): compile-only check root, generated by
    // zig-rewrite/scripts/gen_check_root.py. Zig analyzes lazily, so this
    // root references every ported, non-gated file to force its analysis.
    const port_check = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/port_check.zig", .{src_dir}) },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = true,
    });
    port_check.linker_allow_shlib_undefined = true;
    port_check.allow_so_scripts = true;
    configureNativeDeps(port_check, native);
    // Test-only OpenSSL fixtures for the Station transport tests.
    addTlsFixture(b, port_check.root_module, openssl);
    addIdlImports(b, port_check.root_module, idl);
    const port_check_step = b.step("port-check", "Type-check the ported LNS files listed in src/port_check.zig (no run)");
    port_check_step.dependOn(&port_check.step);

    const acceptance_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = acceptance_source },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = true,
    });
    acceptance_tests.linker_allow_shlib_undefined = true;
    acceptance_tests.allow_so_scripts = true;
    configureNativeDeps(acceptance_tests, native);
    const app_module = b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.fmt("{s}/app.zig", .{src_dir}) },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    app_module.addImport("dbstore", dbstore);
    app_module.addImport("kvstore", kvstore);
    app_module.addImport("functions", functions);
    app_module.addImport("uv", uv);
    app_module.addImport("os", os);
    app_module.addImport("async", async_pkg);
    app_module.addImport("lorawan", lorawan);
    app_module.addImport("compat", compat);
    app_module.addImport("argv", argv);
    app_module.addImport("thrift", thrift);
    app_module.addImport("thrift_uv", thrift_uv);
    acceptance_tests.root_module.addImport("app", app_module);
    const run_acceptance_tests = b.addRunArtifact(acceptance_tests);
    const acceptance_step = b.step("acceptance", "Run generated Gherkin acceptance tests");
    acceptance_step.dependOn(&run_acceptance_tests.step);

    // bin/lns_join (D2): the private join service as its own process, so
    // AppKeys never enter the LNS address space.
    const lns_join_exe = b.addExecutable(.{
        .name = "tagline-lns-join",
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/lns_join_main.zig", .{src_dir}) },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = true,
    });
    lns_join_exe.linker_allow_shlib_undefined = true;
    lns_join_exe.allow_so_scripts = true;
    configureNativeDeps(lns_join_exe, native);
    addIdlImports(b, lns_join_exe.root_module, idl);
    b.installArtifact(lns_join_exe);
    // test/lns_join/service_test runs the executable (dune `%{exe:...}`);
    // the LNS startup tests run both executables.
    const lns_test_paths = b.addOptions();
    lns_test_paths.addOptionPath("lns_join_exe", lns_join_exe.getEmittedBin());
    lns_test_paths.addOptionPath("tagline_exe", exe.getEmittedBin());
    unit_tests.root_module.addOptions("lns_test_paths", lns_test_paths);
    port_check.root_module.addOptions("lns_test_paths", lns_test_paths);

    const outbox_benchmark = b.addExecutable(.{
        .name = "tagline-outbox-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/outbox_benchmark_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    configureNativeDeps(outbox_benchmark, native);
    const outbox_benchmark_run = b.addRunArtifact(outbox_benchmark);
    outbox_benchmark_run.addPassthruArgs();
    const outbox_benchmark_step = b.step("outbox-bench", "Run the opt-in sustained outbox benchmark");
    outbox_benchmark_step.dependOn(&outbox_benchmark_run.step);
}

/// The files of the contract in `idl/tagline`, and the name under
/// which the app imports the code generated from each.
const idl_files = [_]struct { path: []const u8, import: []const u8 }{
    .{ .path = "admin/v1/orchestrator", .import = "admin_idl_orchestrator" },
    .{ .path = "internal/join", .import = "lns_join_idl" },
    .{ .path = "v1/applications", .import = "lns_v1_applications" },
    .{ .path = "v1/common", .import = "lns_v1_common" },
    .{ .path = "v1/devices", .import = "lns_v1_devices" },
    .{ .path = "v1/network", .import = "lns_v1_network" },
    .{ .path = "v1/payloads", .import = "lns_v1_payloads" },
    .{ .path = "v1/system", .import = "lns_v1_system" },
    .{ .path = "v1/tenancy", .import = "lns_v1_tenancy" },
    .{ .path = "v1/traffic", .import = "lns_v1_traffic" },
};

/// The code generated from the contract, one `<name>.zig` per IDL file.
fn generateIdl(b: *std.Build, thrift: *std.Build.Dependency) std.Build.LazyPath {
    var files: [idl_files.len]std.Build.LazyPath = undefined;
    for (idl_files, &files) |file, *path| path.* = b.path(b.fmt("idl/tagline/{s}.thrift", .{file.path}));
    return thrift_build.generate(b, thrift, &files);
}

fn addIdlImports(b: *std.Build, mod: *std.Build.Module, idl: std.Build.LazyPath) void {
    for (idl_files) |file| mod.addAnonymousImport(file.import, .{
        .root_source_file = idl.path(b, b.fmt("{s}.zig", .{std.fs.path.basename(file.path)})),
    });
}

const NativeDeps = struct {
    sqlite_lib: *std.Build.Step.Compile,
    quickjs_lib: *std.Build.Step.Compile,
    dbstore: *std.Build.Module,
    uv: *std.Build.Module,
    os: *std.Build.Module,
    async_pkg: *std.Build.Module,
    lorawan: *std.Build.Module,
    compat: *std.Build.Module,
    argv: *std.Build.Module,
    thrift: *std.Build.Module,
    thrift_uv: *std.Build.Module,
    kvstore: *std.Build.Module,
    functions: *std.Build.Module,
};

/// Give an executable the in-repo packages and link their libraries.
fn configureNativeDeps(compile: *std.Build.Step.Compile, native: NativeDeps) void {
    const mod = compile.root_module;
    mod.addImport("dbstore", native.dbstore);
    mod.addImport("uv", native.uv);
    mod.addImport("os", native.os);
    mod.addImport("async", native.async_pkg);
    mod.addImport("lorawan", native.lorawan);
    mod.addImport("compat", native.compat);
    mod.addImport("argv", native.argv);
    mod.addImport("thrift", native.thrift);
    mod.addImport("thrift_uv", native.thrift_uv);
    mod.addImport("kvstore", native.kvstore);
    mod.addImport("functions", native.functions);
    mod.linkLibrary(native.sqlite_lib);
    mod.linkLibrary(native.quickjs_lib);
}

/// The OpenSSL client and certificates of the Station transport tests.
fn addTlsFixture(b: *std.Build, mod: *std.Build.Module, openssl: bool) void {
    mod.addCSourceFile(.{
        .file = b.path("src/cshim/lw_tls_fixture.c"),
        .flags = &.{if (openssl) "-DTAGLINE_HAS_OPENSSL=1" else "-DTAGLINE_HAS_OPENSSL=0"},
    });
}
