//! The trusted side of process isolation (ADR-0007). A `Supervisor`
//! belongs to one worker thread and keeps at most one sandbox process,
//! bound to one tenant. It forwards invocations to the process and answers
//! its host calls with a `LocalHost` over the tenant store, so grants and
//! limits are enforced here, outside the process running tenant code.
//!
//! The process is replaced when the tenant changes, after
//! `max_invocations`, and after any failure the supervisor cannot attribute
//! to the handler (a crash, a timeout, a protocol error).

const std = @import("std");
const linux = std.os.linux;
const host_mod = @import("../host.zig");
const runtime = @import("../runtime.zig");
const protocol = @import("protocol.zig");
const confine = @import("confine.zig");
const child_mod = @import("child.zig");
const channel_mod = @import("../debug/channel.zig");

/// argv[1] of a sandbox process.
pub const marker = "__tagline-function-sandbox";
/// argv[1] of a confinement self-test process.
pub const selftest_marker = "__tagline-function-sandbox-selftest";

pub const Config = struct {
    /// The binary to execute; it must dispatch `marker` to `sandbox.main`.
    executable: [:0]const u8 = "/proc/self/exe",
    namespaces: confine.NamespacePolicy = .optional,
    address_space_bytes: u64 = 1024 * 1024 * 1024,
    /// Invocations one process serves before it is replaced.
    max_invocations: u32 = 256,
    /// Time past the invocation's own timeout before the process is killed.
    kill_grace_ns: u64 = 1 * std.time.ns_per_s,
    startup_timeout_ns: u64 = 5 * std.time.ns_per_s,
};

pub const SpawnError = error{ SpawnFailed, StartupFailed, OutOfMemory };

const Process = struct {
    pid: linux.pid_t,
    fd: linux.fd_t,
    tenant: []u8,
    invocations: u32 = 0,
    namespaces: bool,
};

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    config: Config,
    process: ?Process = null,
    /// Processes started, for tests and metrics.
    spawned: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Config) Supervisor {
        return .{ .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *Supervisor) void {
        self.stop();
    }

    /// Whether the current process runs in its own namespaces.
    pub fn namespaced(self: *const Supervisor) ?bool {
        return if (self.process) |process| process.namespaces else null;
    }

    /// Run one invocation in the tenant's sandbox process. `request.store`
    /// is the tenant store the host calls use; `request.host` is ignored.
    pub fn invoke(self: *Supervisor, request: runtime.Request) runtime.Outcome {
        const started = protocol.monotonicNs();
        var outcome = self.invokeInner(request, null, null);
        outcome.duration_ns = protocol.monotonicNs() -| started;
        return outcome;
    }

    /// Run one invocation under a debugger (ADR-0013) in a process of its
    /// own, which is ended afterwards. The client's messages are relayed
    /// both ways unread; the kill timer stops while the run waits for the
    /// client. `request.debug` is ignored: the session runs in the process.
    /// `source_url` is `debug.Session.source_url` for that session.
    pub fn invokeDebug(self: *Supervisor, request: runtime.Request, client: channel_mod.Channel, source_url: ?[]const u8) runtime.Outcome {
        self.stop();
        defer self.stop();
        const started = protocol.monotonicNs();
        var outcome = self.invokeInner(request, client, source_url);
        outcome.duration_ns = protocol.monotonicNs() -| started;
        return outcome;
    }

    fn invokeInner(self: *Supervisor, request: runtime.Request, client: ?channel_mod.Channel, source_url: ?[]const u8) runtime.Outcome {
        const allocator = self.allocator;
        if (self.process) |process| {
            if (!std.mem.eql(u8, process.tenant, request.context.tenant) or process.invocations >= self.config.max_invocations) self.stop();
        }
        if (self.process == null) {
            self.process = self.spawn(request.context.tenant, client != null) catch |err| return runtime.Outcome.fail(allocator, .internal, switch (err) {
                error.OutOfMemory => "out of memory",
                error.SpawnFailed => "the function sandbox could not be started",
                error.StartupFailed => "the function sandbox did not start; see the selftest",
            });
        }
        const process = &self.process.?;
        process.invocations += 1;

        var local = host_mod.LocalHost{
            .allocator = allocator,
            .store = request.store,
            .tenant = request.context.tenant,
            .function_name = request.context.function_name,
            .invocation_id = request.context.invocation_id,
            .trace_id = request.context.trace_id,
            .grants = request.grants,
            .limits = request.limits,
            .resolver = request.resolver,
            .secrets = request.secrets,
            .key_sets = request.key_sets,
            .stream_tokens = request.stream_tokens,
            .workflows = request.workflows,
        };
        // Rolls back a transaction the handler left open, including when
        // the process dies mid-transaction.
        defer local.finish();

        const deadline = protocol.monotonicNs() +| request.limits.timeout_ns +| self.config.kill_grace_ns;
        var session = Session{ .allocator = allocator, .request = &request, .host = local.host(), .fd = process.fd, .deadline = deadline, .client = client, .source_url = source_url };
        const result = session.run();
        if (result) |outcome| {
            if (outcome.failure) |kind| switch (kind) {
                // The process state is suspect; start over.
                .out_of_memory, .internal => self.stop(),
                else => {},
            };
            return outcome;
        } else |err| {
            const status = self.kill();
            return switch (err) {
                error.OutOfMemory => runtime.Outcome.fail(allocator, .out_of_memory, "out of memory"),
                error.Timeout => runtime.Outcome.fail(allocator, .timeout, "the invocation exceeded its time limit; the function process was killed"),
                else => runtime.Outcome.fail(allocator, .internal, describeExit(status)),
            };
        }
    }

    /// End the current process, if any.
    pub fn stop(self: *Supervisor) void {
        _ = self.kill();
    }

    /// Kill and reap the process; returns its wait status.
    fn kill(self: *Supervisor) ?u32 {
        const process = self.process orelse return null;
        self.process = null;
        defer self.allocator.free(process.tenant);
        _ = linux.close(process.fd);
        _ = linux.kill(process.pid, .KILL);
        return reap(process.pid);
    }

    fn spawn(self: *Supervisor, tenant: []const u8, debugged: bool) SpawnError!Process {
        const owned_tenant = try self.allocator.dupe(u8, tenant);
        errdefer self.allocator.free(owned_tenant);
        const started = try launch(self.config, marker, debugged);
        errdefer {
            _ = linux.close(started.fd);
            _ = linux.kill(started.pid, .KILL);
            _ = reap(started.pid);
        }
        const deadline = protocol.monotonicNs() +| self.config.startup_timeout_ns;
        const frame = protocol.readFrame(self.allocator, started.fd, deadline) catch return error.StartupFailed;
        defer self.allocator.free(frame.body);
        if (frame.kind != @backingInt(protocol.Kind.ready) or frame.body.len != 1 or frame.body[0] > 1) return error.StartupFailed;
        self.spawned += 1;
        return .{ .pid = started.pid, .fd = started.fd, .tenant = owned_tenant, .namespaces = frame.body[0] == 1 };
    }
};

/// One invocation's exchange with the process.
const Session = struct {
    allocator: std.mem.Allocator,
    request: *const runtime.Request,
    host: host_mod.Host,
    fd: linux.fd_t,
    deadline: u64,
    log_bytes: usize = 0,
    /// The debugger client, for a debug run.
    client: ?channel_mod.Channel = null,
    /// What the debugger client is told the script is called.
    source_url: ?[]const u8 = null,
    client_closed: bool = false,
    /// Since when the run waits for the debugger; the deadline moves on by
    /// the time it waited.
    held_since: ?u64 = null,

    const Error = protocol.IoError || protocol.DecodeError || error{ UnexpectedFrame, HostUnavailable };

    /// How often a debug run's client is checked for messages.
    const client_poll_ms = 10;

    fn run(self: *Session) Error!runtime.Outcome {
        try self.sendInvoke();
        while (true) {
            if (self.client) |client| {
                try self.relayClient(client);
                if (!try protocol.readable(self.fd, client_poll_ms)) {
                    if (self.held_since == null and protocol.monotonicNs() >= self.deadline) return error.Timeout;
                    continue;
                }
            }
            const frame = try protocol.readFrame(self.allocator, self.fd, if (self.held_since == null) self.deadline else std.math.maxInt(u64));
            defer self.allocator.free(frame.body);
            var r = protocol.Reader{ .data = frame.body };
            switch (frame.kind) {
                @backingInt(protocol.Kind.call) => try self.serveCall(&r),
                @backingInt(protocol.Kind.log) => try self.forwardLog(&r),
                @backingInt(protocol.Kind.debug_out) => {
                    const client = self.client orelse return error.UnexpectedFrame;
                    if (!self.client_closed) client.send(frame.body) catch try self.closeClient();
                },
                @backingInt(protocol.Kind.debug_hold) => {
                    if (self.client == null) return error.UnexpectedFrame;
                    const held = try r.boolean();
                    try r.end();
                    const now = protocol.monotonicNs();
                    if (held) {
                        if (self.held_since == null) self.held_since = now;
                    } else if (self.held_since) |since| {
                        self.deadline +|= now -| since;
                        self.held_since = null;
                    }
                },
                @backingInt(protocol.Kind.done) => {
                    const failure = try protocol.failureFromCode(try r.byte());
                    const body = try r.bytes();
                    const error_code = try r.optionalBytes();
                    _ = try r.int();
                    var host_calls: host_mod.CallTimings = .{};
                    for (&host_calls.calls, &host_calls.ns) |*calls, *ns| {
                        calls.* = std.math.cast(u32, try r.int()) orelse return error.Malformed;
                        ns.* = std.math.cast(u64, try r.int()) orelse return error.Malformed;
                    }
                    try r.end();
                    const limit = if (failure == null) self.request.limits.max_result_bytes else 4096;
                    if (body.len > limit) return error.Malformed;
                    if (error_code) |code| if (code.len == 0 or code.len > runtime.max_error_code_bytes) return error.Malformed;
                    const owned_body = try self.allocator.dupe(u8, body);
                    errdefer self.allocator.free(owned_body);
                    const owned_code = if (error_code) |code| try self.allocator.dupe(u8, code) else null;
                    return .{ .allocator = self.allocator, .failure = failure, .body = owned_body, .host_calls = host_calls, .error_code = owned_code };
                },
                else => return error.UnexpectedFrame,
            }
        }
    }

    /// Send the client's waiting messages to the process.
    fn relayClient(self: *Session, client: channel_mod.Channel) Error!void {
        while (!self.client_closed) {
            const message = (client.poll(self.allocator) catch return self.closeClient()) orelse return;
            defer self.allocator.free(message);
            if (message.len + 1 > protocol.max_frame_bytes) continue;
            var w = try protocol.Writer.init(self.allocator, .debug_message);
            defer w.deinit();
            try w.raw(message);
            try protocol.sendAll(self.fd, w.frame(), self.sendDeadline());
        }
    }

    /// Tell the process the client left: its run is aborted.
    fn closeClient(self: *Session) Error!void {
        if (self.client_closed) return;
        self.client_closed = true;
        var w = try protocol.Writer.init(self.allocator, .debug_close);
        defer w.deinit();
        try protocol.sendAll(self.fd, w.frame(), self.sendDeadline());
    }

    fn sendDeadline(self: *const Session) u64 {
        return if (self.held_since == null) self.deadline else protocol.monotonicNs() +| std.time.ns_per_s;
    }

    fn sendInvoke(self: *Session) Error!void {
        const request = self.request;
        var w = try protocol.Writer.init(self.allocator, .invoke);
        defer w.deinit();
        try w.bytes(request.source);
        try w.bytes(request.filename);
        try w.bytes(request.handler);
        try w.bytes(request.event_json);
        const context = request.context;
        try w.bytes(context.invocation_id);
        try w.bytes(context.function_name);
        try w.int(context.version);
        try w.bytes(context.tenant);
        try w.bytes(context.trigger);
        try w.int(context.attempt);
        try w.optionalBytes(context.identity);
        try w.optionalBytes(context.trace_id);
        try w.optionalBytes(context.parent_id);
        try w.optionalBytes(context.workflow_json);
        try protocol.writeStruct(&w, request.limits);
        try w.byte(@intFromBool(self.client != null));
        try w.optionalBytes(if (self.client != null) self.source_url else null);
        try protocol.sendAll(self.fd, w.frame(), self.deadline);
    }

    fn forwardLog(self: *Session, r: *protocol.Reader) Error!void {
        const level_code = try r.byte();
        const message = try r.bytes();
        const fields = try r.bytes();
        try r.end();
        const level = protocol.decodeEnum(runtime.LogLevel, level_code) orelse return error.Malformed;
        if (@backingInt(level) < self.request.limits.min_log_level) return;
        // The process bounds its logs too; this bound holds if it does not.
        // Fields are kept whole or dropped: cut JSON would not parse.
        if (self.log_bytes >= self.request.limits.max_log_bytes) return;
        const allowed = @min(message.len, self.request.limits.max_log_bytes - self.log_bytes);
        self.log_bytes += allowed;
        const kept_fields = if (fields.len <= self.request.limits.max_log_bytes - self.log_bytes) fields else "";
        self.log_bytes += kept_fields.len;
        const sink = self.request.log orelse return;
        sink.write(sink.context, level, &self.request.context, message[0..allowed], kept_fields);
    }

    fn serveCall(self: *Session, r: *protocol.Reader) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var w = try protocol.Writer.init(self.allocator, .reply);
        defer w.deinit();
        try w.byte(0);
        const op_code = try r.byte();
        const op = protocol.decodeEnum(protocol.Op, op_code) orelse return error.Malformed;
        self.dispatch(arena, op, r, &w) catch |err| switch (err) {
            error.Malformed => return error.Malformed,
            else => |host_err| {
                w.list.shrinkRetainingCapacity(5);
                try w.byte(protocol.errorCode(host_err));
            },
        };
        try protocol.sendAll(self.fd, w.frame(), self.deadline);
    }

    fn dispatch(self: *Session, arena: std.mem.Allocator, op: protocol.Op, r: *protocol.Reader, w: *protocol.Writer) (host_mod.Error || protocol.DecodeError)!void {
        const host = self.host;
        switch (op) {
            .kv_get => {
                const key = try r.bytes();
                try r.end();
                try w.optionalBytes(try host.kvGet(arena, key));
            },
            .kv_put => {
                const key = try r.bytes();
                const value = try r.bytes();
                try r.end();
                try host.kvPut(key, value);
            },
            .kv_delete => {
                const key = try r.bytes();
                try r.end();
                try w.byte(@intFromBool(try host.kvDelete(key)));
            },
            .kv_increment => {
                const key = try r.bytes();
                const by = try r.int();
                try r.end();
                try w.int(try host.kvIncrement(key, by));
            },
            .kv_scan => {
                const prefix = try r.bytes();
                const limit = try r.unsigned(usize);
                try r.end();
                const entries = try host.kvScan(arena, prefix, limit);
                try w.int(@intCast(entries.len));
                for (entries) |entry| {
                    try w.bytes(entry.key);
                    try w.bytes(entry.value);
                }
            },
            .publish => {
                const destination = try r.bytes();
                const event_type = try r.bytes();
                const json = try r.bytes();
                const raw = try r.optionalBytes();
                try r.end();
                const id = try host.publish(destination, event_type, .{ .json = json, .raw = raw });
                try w.bytes(&id);
            },
            .begin => {
                try r.end();
                try host.begin();
            },
            .commit => {
                try r.end();
                try host.commit();
            },
            .rollback => {
                try r.end();
                host.rollback();
            },
            .doc_get => {
                const collection = try r.bytes();
                const id = try r.bytes();
                const include = try r.bytes();
                try r.end();
                try w.optionalBytes(try host.docGet(arena, collection, id, include));
            },
            .doc_write => {
                const op_value = try child_mod.decodeWriteOp(r);
                try r.end();
                const written = try host.docWrite(op_value);
                try w.byte(@intFromBool(written != null));
                if (written) |result| {
                    try w.byte(switch (result.op) {
                        .create => 0,
                        .update => 1,
                        .delete => 2,
                    });
                    try w.int(result.version);
                    try w.int(result.seq);
                }
            },
            .doc_query => {
                const collection = try r.bytes();
                const spec = try r.bytes();
                try r.end();
                try w.bytes(try host.docQuery(arena, collection, spec));
            },
            .doc_get_many => {
                const collection = try r.bytes();
                const ids = try r.bytes();
                try r.end();
                try w.bytes(try host.docGetMany(arena, collection, ids));
            },
            .secret_get => {
                const name = try r.bytes();
                try r.end();
                try w.optionalBytes(try host.secretGet(arena, name));
            },
            .key_set => {
                const uri = try r.bytes();
                const refresh = try r.byte();
                try r.end();
                try w.bytes(try host.keySet(arena, uri, refresh != 0));
            },
            .stream_token => {
                const channels = try r.bytes();
                const ttl_ms = try r.int();
                const send = try r.byte();
                try r.end();
                try w.bytes(try host.streamToken(arena, channels, ttl_ms, send != 0));
            },
            .workflow_start => {
                const name = try r.bytes();
                const run_id = try r.bytes();
                const input_json = try r.bytes();
                try r.end();
                try host.workflowStart(name, run_id, input_json);
            },
        }
    }
};

// --- process control -------------------------------------------------------------------

const Started = struct { pid: linux.pid_t, fd: linux.fd_t };

/// Fork and execute `config.executable` with the sandbox arguments. The
/// child gets the socket as descriptor 3, /dev/null as stdio, and no other
/// descriptors, and dies with this thread.
fn launch(config: Config, comptime which: [:0]const u8, nonblocking_child: bool) SpawnError!Started {
    var pair: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.SpawnFailed;
    var parent_end_open = true;
    defer if (parent_end_open) {
        _ = linux.close(pair[0]);
    };
    defer _ = linux.close(pair[1]);
    // A debug sandbox must look for messages without waiting, and may not
    // call `poll`: its end reads without blocking instead. The flag
    // belongs to its end only, and survives dup2 and exec.
    if (nonblocking_child and linux.errno(linux.fcntl(pair[1], linux.F.SETFL, linux.SOCK.NONBLOCK)) != .SUCCESS) return error.SpawnFailed;
    const null_rc = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(null_rc) != .SUCCESS) return error.SpawnFailed;
    const dev_null: linux.fd_t = @intCast(null_rc);
    defer _ = linux.close(dev_null);

    // Everything the child needs is prepared before fork: after it, the
    // child runs only system calls.
    const parent = linux.getpid();
    var parent_buffer: [24]u8 = undefined;
    var limit_buffer: [24]u8 = undefined;
    const parent_z = std.fmt.bufPrintSentinel(&parent_buffer, "{d}", .{parent}, 0) catch unreachable;
    const limit_z = std.fmt.bufPrintSentinel(&limit_buffer, "{d}", .{config.address_space_bytes}, 0) catch unreachable;
    const argv = [_:null]?[*:0]const u8{ config.executable.ptr, which.ptr, @tagName(config.namespaces).ptr, parent_z.ptr, limit_z.ptr };
    const envp = [_:null]?[*:0]const u8{};
    const child_end = pair[1];

    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) return error.SpawnFailed;
    if (fork_rc == 0) {
        for ([_]linux.fd_t{ 0, 1, 2 }) |fd| {
            if (linux.errno(linux.dup2(dev_null, fd)) != .SUCCESS) linux.exit_group(127);
        }
        if (child_end == child_mod.socket_fd) {
            // dup2 onto itself keeps close-on-exec set.
            if (linux.errno(linux.fcntl(child_end, linux.F.SETFD, 0)) != .SUCCESS) linux.exit_group(127);
        } else if (linux.errno(linux.dup2(child_end, child_mod.socket_fd)) != .SUCCESS) linux.exit_group(127);
        // The parent may ignore SIGPIPE, and an ignored signal stays
        // ignored across execve: give the sandbox the default.
        const default_pipe: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(.PIPE, &default_pipe, null);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
        if (linux.getppid() != parent) linux.exit_group(127);
        _ = linux.close_range(child_mod.socket_fd + 1, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
        _ = linux.execve(config.executable.ptr, &argv, &envp);
        linux.exit_group(127);
    }
    parent_end_open = false;
    return .{ .pid = @intCast(fork_rc), .fd = pair[0] };
}

fn reap(pid: linux.pid_t) ?u32 {
    while (true) {
        var status: i32 = 0;
        const rc = linux.waitpid(pid, &status, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => return @bitCast(status),
            .INTR => continue,
            else => return null,
        }
    }
}

fn describeExit(status: ?u32) []const u8 {
    const value = status orelse return "the function process failed";
    if (linux.W.IFSIGNALED(value)) {
        return switch (linux.W.TERMSIG(value)) {
            .SYS => "the function process was killed: it made a system call the sandbox does not allow",
            .KILL => "the function process was killed",
            .SEGV, .BUS, .ILL, .ABRT => "the function process crashed",
            else => "the function process ended on a signal",
        };
    }
    return switch (linux.W.EXITSTATUS(value)) {
        child_mod.exit_confinement_failed => "the function process could not confine itself",
        child_mod.exit_protocol => "the function process broke the sandbox protocol",
        else => "the function process exited unexpectedly",
    };
}

pub const SelftestError = SpawnError || error{ PolicyNotEnforced, Unconfined };

/// Start a process that confines itself and probes the policy from the
/// inside; succeed only if it was killed for a forbidden system call after
/// being refused a file and a socket.
pub fn selftest(config: Config) SelftestError!void {
    const started = try launch(config, selftest_marker, false);
    _ = linux.close(started.fd);
    const status = reap(started.pid) orelse return error.SpawnFailed;
    if (linux.W.IFSIGNALED(status) and linux.W.TERMSIG(status) == .SYS) return;
    if (linux.W.IFEXITED(status)) switch (linux.W.EXITSTATUS(status)) {
        child_mod.exit_open_allowed, child_mod.exit_socket_allowed, child_mod.exit_fork_survived => return error.PolicyNotEnforced,
        child_mod.exit_confinement_failed => return error.Unconfined,
        else => {},
    };
    return error.SpawnFailed;
}
