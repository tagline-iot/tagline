//! Confinement a sandbox process applies to itself after `execve`, before
//! it reads any untrusted input. The process is single-threaded here.
//!
//! 1. Resource limits: address space, no core dumps, no file growth, few
//!    descriptors.
//! 2. Namespaces (user, mount, network, IPC, UTS, cgroup), so even a
//!    syscall the filter allows sees no network and no host IPC. Optional
//!    by default: unprivileged user namespaces are disabled on some hosts.
//! 3. `no_new_privs` and a non-dumpable process.
//! 4. A seccomp filter. Memory, time, futex, and reads and writes on the
//!    descriptors it already has are allowed. Filesystem and socket calls
//!    fail with EACCES, so library code that probes files degrades
//!    instead of dying. Every other system call kills the process.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const NamespacePolicy = enum {
    /// Do not create namespaces.
    disabled,
    /// Create them when the kernel allows it.
    optional,
    /// Fail confinement when they cannot be created.
    required,
};

pub const Options = struct {
    namespaces: NamespacePolicy = .optional,
    /// RLIMIT_AS for the whole process. QuickJS has its own, lower heap
    /// limit per invocation; this bounds native allocations as well.
    address_space_bytes: u64 = 1024 * 1024 * 1024,
};

pub const Report = struct {
    namespaces: bool,
};

pub const Error = error{ ResourceLimit, Namespaces, NoNewPrivs, Seccomp };

extern "c" fn tzset() void;

pub fn apply(options: Options) Error!Report {
    // Load the time zone now; afterwards /etc/localtime cannot be opened.
    tzset();

    try setLimit(.AS, options.address_space_bytes);
    try setLimit(.CORE, 0);
    try setLimit(.FSIZE, 0);
    try setLimit(.NOFILE, 8);

    var namespaces = false;
    if (options.namespaces != .disabled) {
        const flags = linux.CLONE.NEWUSER | linux.CLONE.NEWNS | linux.CLONE.NEWNET | linux.CLONE.NEWIPC | linux.CLONE.NEWUTS | linux.CLONE.NEWCGROUP;
        if (linux.errno(linux.unshare(flags)) == .SUCCESS) {
            namespaces = true;
        } else if (options.namespaces == .required) return error.Namespaces;
    }

    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) return error.NoNewPrivs;
    _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    try installFilter();
    return .{ .namespaces = namespaces };
}

fn setLimit(resource: linux.rlimit_resource, value: u64) Error!void {
    const limit = linux.rlimit{ .cur = value, .max = value };
    if (linux.errno(linux.setrlimit(resource, &limit)) != .SUCCESS) return error.ResourceLimit;
}

// --- seccomp ---------------------------------------------------------------------------

/// Classic BPF instruction, as `struct sock_filter`.
const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

const BPF_LD_W_ABS: u16 = 0x00 | 0x00 | 0x20;
const BPF_JMP_JEQ_K: u16 = 0x05 | 0x10 | 0x00;
const BPF_JMP_JGE_K: u16 = 0x05 | 0x30 | 0x00;
const BPF_RET_K: u16 = 0x06 | 0x00;

const SECCOMP = linux.SECCOMP;

/// AUDIT_ARCH_* of the build target (std's table does not compile on
/// every target in Zig 0.17).
const audit_arch: u32 = switch (builtin.cpu.arch) {
    .x86_64 => 0xC000003E,
    .aarch64 => 0xC00000B7,
    .riscv64 => 0xC00000F3,
    else => @compileError("the function sandbox supports x86_64, aarch64 and riscv64"),
};
const offset_nr = @offsetOf(SECCOMP.data, "nr");
const offset_arch = @offsetOf(SECCOMP.data, "arch");

/// System calls the sandbox needs to run QuickJS and talk to its socket.
const allowed = [_][]const u8{
    "read",            "write",      "readv",         "writev",          "close",
    "mmap",            "munmap",     "mremap",        "mprotect",        "madvise",
    "brk",             "futex",      "clock_gettime", "clock_getres",    "gettimeofday",
    "time",            "getrandom",  "rt_sigreturn",  "rt_sigprocmask",  "sigaltstack",
    "exit",            "exit_group", "sched_yield",   "restart_syscall", "nanosleep",
    "clock_nanosleep", "getpid",     "gettid",
};

/// System calls that fail with EACCES instead of killing the process.
const refused = [_][]const u8{
    "open",       "openat",     "openat2",    "creat",      "stat",
    "lstat",      "fstat",      "newfstatat", "statx",      "access",
    "faccessat",  "faccessat2", "readlink",   "readlinkat", "socket",
    "socketpair", "getcwd",     "uname",
};

fn countPresent(comptime names: []const []const u8) usize {
    var count: usize = 0;
    for (names) |name| {
        if (@hasField(linux.SYS, name)) count += 1;
    }
    return count;
}

const allowed_count = countPresent(&allowed);
const refused_count = countPresent(&refused);
/// arch load + arch check + nr load + x32 check (x86_64) + one compare per
/// call + kill + errno + allow.
const program_len = 3 + @as(usize, @intFromBool(builtin.cpu.arch == .x86_64)) + allowed_count + refused_count + 3;

fn buildProgram() [program_len]SockFilter {
    var filter: [program_len]SockFilter = undefined;
    var index: usize = 0;
    const kill_index = program_len - 3;
    const errno_index = program_len - 2;
    const allow_index = program_len - 1;

    filter[index] = .{ .code = BPF_LD_W_ABS, .jt = 0, .jf = 0, .k = offset_arch };
    index += 1;
    // A foreign architecture (for example 32-bit calls on x86_64) is killed.
    filter[index] = .{ .code = BPF_JMP_JEQ_K, .jt = 0, .jf = @intCast(kill_index - index - 1), .k = audit_arch };
    index += 1;
    filter[index] = .{ .code = BPF_LD_W_ABS, .jt = 0, .jf = 0, .k = offset_nr };
    index += 1;
    if (builtin.cpu.arch == .x86_64) {
        // x32 system calls share the architecture value; they set this bit.
        filter[index] = .{ .code = BPF_JMP_JGE_K, .jt = @intCast(kill_index - index - 1), .jf = 0, .k = 0x40000000 };
        index += 1;
    }
    inline for (allowed) |name| {
        if (@hasField(linux.SYS, name)) {
            filter[index] = .{ .code = BPF_JMP_JEQ_K, .jt = @intCast(allow_index - index - 1), .jf = 0, .k = @intCast(@backingInt(@field(linux.SYS, name))) };
            index += 1;
        }
    }
    inline for (refused) |name| {
        if (@hasField(linux.SYS, name)) {
            filter[index] = .{ .code = BPF_JMP_JEQ_K, .jt = @intCast(errno_index - index - 1), .jf = 0, .k = @intCast(@backingInt(@field(linux.SYS, name))) };
            index += 1;
        }
    }
    std.debug.assert(index == kill_index);
    filter[kill_index] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP.RET.KILL_PROCESS };
    filter[errno_index] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP.RET.ERRNO | @as(u32, @backingInt(linux.E.ACCES)) };
    filter[allow_index] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP.RET.ALLOW };
    return filter;
}

const program = buildProgram();

fn installFilter() Error!void {
    if (program_len > 255) @compileError("jump offsets must fit in a byte");
    const fprog = SockFprog{ .len = program_len, .filter = &program };
    if (linux.errno(linux.seccomp(SECCOMP.SET_MODE_FILTER, 0, &fprog)) != .SUCCESS) return error.Seccomp;
}

test "the filter program is well formed" {
    try std.testing.expect(program_len < 255);
    try std.testing.expectEqual(SECCOMP.RET.KILL_PROCESS, program[program_len - 3].k);
    // Every jump lands inside the program.
    for (program, 0..) |instruction, index| {
        if (instruction.code == BPF_JMP_JEQ_K or instruction.code == BPF_JMP_JGE_K) {
            try std.testing.expect(index + 1 + instruction.jt < program_len);
            try std.testing.expect(index + 1 + instruction.jf < program_len);
        }
    }
    try std.testing.expect(@hasField(linux.SYS, "openat"));
}
