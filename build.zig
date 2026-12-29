const std = @import("std");
const functions_build = @import("functions/build.zig");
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
    functions_build.addBuiltinModules(b, functions, b.path("functions"), b.dependency("quickjs", .{ .target = b.graph.host, .optimize = .ReleaseSafe }));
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

    // tools/thrift_gen (OCaml port, D7): a host executable that emits Zig
    // codecs. The thrift_gen test fixtures are generated from the IDL at
    // build time and attached as self-contained anonymous modules.
    const thrift_gen = b.addExecutable(.{
        .name = "thrift_gen",
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/thrift_gen_main.zig", .{src_dir}) },
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    thrift_gen.root_module.addImport("compat", b.dependency("compat", .{ .target = b.graph.host, .optimize = .Debug }).module("compat"));
    const thrift_gen_step = b.step("thrift-gen", "Build the Thrift IDL code generator");
    thrift_gen_step.dependOn(&b.addInstallArtifact(thrift_gen, .{}).step);
    const thrift_fixture_run = b.addRunArtifact(thrift_gen);
    thrift_fixture_run.addArgs(&.{ "zig", "--out" });
    const thrift_fixture_dir = thrift_fixture_run.addOutputDirectoryArg("thrift_gen_fixture");
    thrift_fixture_run.addFileArg(.{ .cwd_relative = b.fmt("{s}/tools/thrift_gen/test/sample.thrift", .{src_dir}) });
    thrift_fixture_run.addFileArg(.{ .cwd_relative = b.fmt("{s}/tools/thrift_gen/test/common.thrift", .{src_dir}) });
    thrift_fixture_run.addFileArg(.{ .cwd_relative = b.fmt("{s}/lib/thrift/transport/test/fixture.thrift", .{src_dir}) });
    // Generated reconciler admin API (lib/admin_idl) from the vendored
    // contract (vendor/tagline-idl, D7).
    const admin_idl_run = b.addRunArtifact(thrift_gen);
    admin_idl_run.addArgs(&.{ "zig", "--out" });
    const admin_idl_dir = admin_idl_run.addOutputDirectoryArg("admin_idl");
    admin_idl_run.addFileArg(b.path("vendor/tagline-idl/tagline/admin/v1/orchestrator.thrift"));
    // Generated private JoinService API (lib/lns_join/dune) from the
    // vendored contract.
    const join_idl_run = b.addRunArtifact(thrift_gen);
    join_idl_run.addArgs(&.{ "zig", "--out" });
    const join_idl_dir = join_idl_run.addOutputDirectoryArg("join_idl");
    join_idl_run.addFileArg(b.path("vendor/tagline-idl/tagline/internal/join.thrift"));
    // Generated public management API (lib/lns_rpc/dune) from the vendored
    // v1 contract; each file is bound in src/app/lns/rpc/<name>.zig.
    const lns_v1_run = b.addRunArtifact(thrift_gen);
    lns_v1_run.addArgs(&.{ "zig", "--out" });
    const lns_v1_dir = lns_v1_run.addOutputDirectoryArg("lns_v1_idl");
    const lns_v1_files = [_][]const u8{ "common", "system", "tenancy", "network", "devices", "applications", "payloads", "traffic" };
    for (lns_v1_files) |name| lns_v1_run.addFileArg(b.path(b.fmt("vendor/tagline-idl/tagline/v1/{s}.thrift", .{name})));
    exe.root_module.addAnonymousImport("lns_join_idl", .{ .root_source_file = join_idl_dir.path(b, "join.zig") });
    exe.root_module.addAnonymousImport("admin_idl_orchestrator", .{ .root_source_file = admin_idl_dir.path(b, "orchestrator.zig") });
    for (lns_v1_files) |name| exe.root_module.addAnonymousImport(b.fmt("lns_v1_{s}", .{name}), .{ .root_source_file = lns_v1_dir.path(b, b.fmt("{s}.zig", .{name})) });
    for ([_]*std.Build.Module{unit_tests.root_module}) |m| {
        m.addAnonymousImport("admin_idl_orchestrator", .{ .root_source_file = admin_idl_dir.path(b, "orchestrator.zig") });
        m.addAnonymousImport("lns_join_idl", .{ .root_source_file = join_idl_dir.path(b, "join.zig") });
        for (lns_v1_files) |name| m.addAnonymousImport(b.fmt("lns_v1_{s}", .{name}), .{ .root_source_file = lns_v1_dir.path(b, b.fmt("{s}.zig", .{name})) });
        m.addAnonymousImport("thrift_gen_sample", .{ .root_source_file = thrift_fixture_dir.path(b, "sample.zig") });
        m.addAnonymousImport("thrift_gen_common", .{ .root_source_file = thrift_fixture_dir.path(b, "common.zig") });
        m.addAnonymousImport("thrift_eio_fixture", .{ .root_source_file = thrift_fixture_dir.path(b, "fixture.zig") });
    }

    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run LoRaWAN server unit tests");
    test_step.dependOn(&run_unit_tests.step);
    // The tests of the packages that hold code of this app.
    for ([_]*std.Build.Module{ uv, os, async_pkg, lorawan, compat, argv }) |package| {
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
    port_check.root_module.addAnonymousImport("admin_idl_orchestrator", .{ .root_source_file = admin_idl_dir.path(b, "orchestrator.zig") });
    port_check.root_module.addAnonymousImport("lns_join_idl", .{ .root_source_file = join_idl_dir.path(b, "join.zig") });
    for (lns_v1_files) |name| port_check.root_module.addAnonymousImport(b.fmt("lns_v1_{s}", .{name}), .{ .root_source_file = lns_v1_dir.path(b, b.fmt("{s}.zig", .{name})) });
    port_check.root_module.addAnonymousImport("thrift_gen_sample", .{ .root_source_file = thrift_fixture_dir.path(b, "sample.zig") });
    port_check.root_module.addAnonymousImport("thrift_gen_common", .{ .root_source_file = thrift_fixture_dir.path(b, "common.zig") });
    port_check.root_module.addAnonymousImport("thrift_eio_fixture", .{ .root_source_file = thrift_fixture_dir.path(b, "fixture.zig") });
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
    acceptance_tests.root_module.addImport("app", app_module);
    const run_acceptance_tests = b.addRunArtifact(acceptance_tests);
    const acceptance_step = b.step("acceptance", "Run generated Gherkin acceptance tests");
    acceptance_step.dependOn(&run_acceptance_tests.step);

    // test/thrift_gen/interop_server: the generated Example service for the
    // Python interop oracle (python_interop.py).
    const thrift_interop = b.addExecutable(.{
        .name = "thrift_interop_server",
        .root_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/thrift_interop_main.zig", .{src_dir}) },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    configureNativeDeps(thrift_interop, native);
    thrift_interop.root_module.addAnonymousImport("thrift_gen_sample", .{ .root_source_file = thrift_fixture_dir.path(b, "sample.zig") });
    thrift_interop.root_module.addAnonymousImport("thrift_gen_common", .{ .root_source_file = thrift_fixture_dir.path(b, "common.zig") });
    const thrift_interop_step = b.step("thrift-interop", "Build the thrift_gen interop server");
    thrift_interop_step.dependOn(&b.addInstallArtifact(thrift_interop, .{}).step);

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
    lns_join_exe.root_module.addAnonymousImport("lns_join_idl", .{ .root_source_file = join_idl_dir.path(b, "join.zig") });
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
