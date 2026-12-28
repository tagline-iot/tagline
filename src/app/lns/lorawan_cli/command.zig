//! `lorawan serve`: the basic LoRaWAN network server (GWMP UDP listener and
//! gateway sessions; no join server, RPC or storage), its command line, and
//! the green/blue roles of ADR-0003.
//!
//! Serving runs on its own libuv loop:
//! - SIGINT/SIGTERM are `uv_signal_t` handles (Eio's flag + condition
//!   becomes a loop callback).
//! - Without `--handover-dir` the process is active at once (`READY=1`).
//! - With it the process is in standby until it holds the lock (polled every
//!   10 ms on the runtime clock), restores the gateway snapshot, serves, and
//!   on a signal drains, writes the snapshot and releases the lock.
//! - Draining stops receiving and lets the consumer empty the uplink queue
//!   for at most `--drain-timeout` seconds (1 ms polls).
//!
//! Until MAC processing exists the consumer decodes the JSON payloads and
//! logs them (scope `lorawan.serve`), with the OCaml wording.

const std = @import("std");
const Allocator = std.mem.Allocator;
const argv = @import("../lns_cli/argv.zig");
const handover = @import("handover.zig");
const systemd = @import("systemd.zig");
const unix = @import("unix.zig");
const ipaddr = @import("compat").ipaddr;
const parse = @import("compat").parse;
const logger = @import("../../../lib/logger.zig");
const core = @import("uv").async_core;
const uv_runtime = @import("uv").runtime;
const uv = @import("uv");
const Gwmp = @import("lorawan").gwmp;
const Json = @import("lorawan").gwmp_json;
const S = @import("lorawan").udp_session;
const udp_listener = @import("../../../lib/gwmp/udp_listener.zig");
const sd = @import("../../../lib/sd_daemon.zig");
const gateway_snapshot = @import("lorawan").gateway_snapshot;

pub const log_source = "lorawan.serve";
pub const default_port = 1700;

extern "c" fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) c_int;

/// C `printf` of one double (OCaml's `Printf` float conversions).
fn cfloat(buf: []u8, comptime fmt: [:0]const u8, x: f64) []const u8 {
    const n = snprintf(buf.ptr, buf.len, fmt, x);
    return buf[0..@min(@as(usize, @intCast(@max(n, 0))), buf.len - 1)];
}

// ------------------------------------------------------------- addresses

pub const Listen = struct { ip: ipaddr.Ip, port: u16 };

pub const ParsedListen = union(enum) { ok: Listen, err: ipaddr.Message };

/// `parse_listen`: `ADDR[:PORT]`, port 1700 by default and in 1..65535.
pub fn parseListen(s: []const u8) ParsedListen {
    switch (ipaddr.withPortOfString(default_port, s)) {
        .err => |m| return .{ .err = m },
        .ok => |v| {
            if (v.port < 1 or v.port > 65535) {
                var m: ipaddr.Message = .{};
                m.len = if (std.fmt.bufPrint(&m.buf, "port {d} is not in 1..65535", .{v.port})) |t| t.len else |_| 0;
                return .{ .err = m };
            }
            return .{ .ok = .{ .ip = v.ip, .port = @intCast(v.port) } };
        },
    }
}

/// `listen_to_string`: `a.b.c.d:port` or `[v6]:port`.
pub fn formatListen(l: Listen, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (l.ip) {
        .v4 => try w.print("{f}:{d}", .{ l.ip, l.port }),
        .v6 => try w.print("[{f}]:{d}", .{ l.ip, l.port }),
    }
}

pub fn listenToString(buf: []u8, l: Listen) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    formatListen(l, &w) catch {};
    return w.buffered();
}

fn listenOfSockaddr(storage: *const std.c.sockaddr.storage) ?Listen {
    switch (storage.family) {
        std.c.AF.INET => {
            const a: *const std.c.sockaddr.in = @ptrCast(@alignCast(storage));
            return .{ .ip = .{ .v4 = @bitCast(a.addr) }, .port = std.mem.bigToNative(u16, a.port) };
        },
        std.c.AF.INET6 => {
            const a: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(storage));
            var groups: [8]u16 = undefined;
            for (&groups, 0..) |*g, i| g.* = std.mem.readInt(u16, a.addr[i * 2 ..][0..2], .big);
            return .{ .ip = .{ .v6 = groups }, .port = std.mem.bigToNative(u16, a.port) };
        },
        else => return null,
    }
}

// ------------------------------------------------------------ conversions

const Converted = argv.Matches.Converted;

fn listenConv(_: void, arena: Allocator, s: []const u8) Allocator.Error!Converted(Listen) {
    return switch (parseListen(s)) {
        .ok => |l| .{ .ok = l },
        .err => |m| .{ .err = try std.fmt.allocPrint(arena, "invalid address {f}: {s}", .{ parse.quoted(s), m.text() }) },
    };
}

fn stringConv(_: void, _: Allocator, s: []const u8) Allocator.Error!Converted([]const u8) {
    return .{ .ok = s };
}

fn gatewayConv(_: void, arena: Allocator, s: []const u8) Allocator.Error!Converted(Gwmp.GatewayEui) {
    if (Gwmp.GatewayEui.ofHex(s)) |eui| return .{ .ok = eui };
    return .{ .err = try std.fmt.allocPrint(arena, "invalid gateway EUI {f}: expected 16 hex digits", .{parse.quoted(s)}) };
}

/// `positive_int ?max`.
fn positiveInt(max: ?i64, arena: Allocator, s: []const u8) Allocator.Error!Converted(i64) {
    const n = parse.intOfString(s) orelse return .{ .err = "must be a positive integer" };
    if (n <= 0) return .{ .err = "must be a positive integer" };
    if (max) |m| if (n > m) return .{ .err = try std.fmt.allocPrint(arena, "must be at most {d}", .{m}) };
    return .{ .ok = n };
}

fn positiveSeconds(_: void, _: Allocator, s: []const u8) Allocator.Error!Converted(f64) {
    const f = parse.floatOfString(s) orelse return .{ .err = "must be a positive number of seconds" };
    if (!std.math.isFinite(f) or !(f > 0)) return .{ .err = "must be a positive number of seconds" };
    return .{ .ok = f };
}

// ------------------------------------------------------------ the command

pub const exits = argv.withDefaults(&.{.{ .code = 1, .doc = "on bind or runtime failure, or an unusable inherited socket." }});

const opt = struct {
    const udp_listen = 0;
    const udp_listen_fd = 1;
    const udp_recv_buffer = 2;
    const udp_queue = 3;
    const gateway_timeout = 4;
    const gateway = 5;
    const handover_dir = 6;
    const drain_timeout = 7;
    const verbose = 8;
};

pub const serve_cmd: argv.Command = .{
    .name = "serve",
    .doc = "Run the basic LoRaWAN network server (no join server, no RPC) in the foreground.",
    .exits = &exits,
    .man = &.{
        "Starts only the basic LoRaWAN network server: the GWMP UDP listener and gateway session handling. It runs no join server, no RPC service and no storage; use $(mname) lns serve for those.",
        "Listens for Semtech UDP (GWMP v2) gateways on $(b,--udp-listen), acknowledges PUSH_DATA and PULL_DATA, decodes the rxpk/stat and TX_ACK JSON, and logs uplinks at info level (payload bytes and undecodable JSON at debug level, TX_ACK errors at warning level). SIGINT or SIGTERM stops the server with exit code 0.",
        "GWMP has no authentication. With $(b,--gateway) only the listed gateways are served: PUSH_DATA, PULL_DATA and TX_ACK from any other gateway get no reply and are not processed; the first one from each EUI is logged at warning level. Use it for any listener not bound to loopback.",
        "With $(b,--udp-listen-fd NAME) the socket is inherited from systemd socket activation instead of bound. With NOTIFY_SOCKET set, READY=1, STATUS=standby/active/draining and STOPPING=1 are sent (sd_notify). With $(b,--handover-dir) several processes can share one socket green/blue: only the one holding the lock reads it, and on SIGINT/SIGTERM it drains, hands its gateway table over through a snapshot and exits 0, while a standby exits 0 at once. See docs/adr/0003-lorawan-green-blue-deploy.md.",
        "IPv6 addresses take a port only in full form, for example $(b,0:0:0:0:0:0:0:1:1700); a short form such as $(b,::1) uses the default port 1700.",
    },
    .options = &.{
        .{ .long = "udp-listen", .kind = .opt, .docv = "ADDR[:PORT]", .doc = "Listen for GWMP gateways on this UDP address (port 1700 by default). Exactly one of $(b,--udp-listen) and $(b,--udp-listen-fd) is required." },
        .{ .long = "udp-listen-fd", .kind = .opt, .docv = "NAME", .doc = "Serve GWMP on the inherited datagram socket named $(docv) in LISTEN_FDNAMES (systemd socket activation, $(b,FileDescriptorName=) in the .socket unit). LISTEN_PID must be this process. Exits 1 if the socket is missing or is not a bound inet datagram socket." },
        .{ .long = "udp-recv-buffer", .kind = .opt, .docv = "BYTES", .absent = "65535", .doc = "UDP receive buffer size; longer datagrams are truncated." },
        .{ .long = "udp-queue", .kind = .opt, .docv = "N", .absent = "1024", .doc = "Uplink queue depth; uplinks beyond it are dropped." },
        .{ .long = "gateway-timeout", .kind = .opt, .docv = "SECONDS", .absent = "30", .doc = "How long a gateway's PULL_DATA address stays valid." },
        .{ .long = "gateway", .kind = .opt_all, .docv = "EUI", .doc = "Serve only this gateway (16 hex digits, any case). Repeat for more gateways. Datagrams from other gateways get no reply and are not processed. Without it every gateway is accepted; recommended for any listener not bound to loopback." },
        .{ .long = "handover-dir", .kind = .opt, .docv = "DIR", .doc = "Green/blue roles (ADR-0003): start in standby and become active once this process holds the lock on $(docv)/active.lock; on SIGINT/SIGTERM drain, write the gateway table to $(docv)/gateways.snapshot and release the lock. $(docv) must exist and be neither group- nor world-writable." },
        .{ .long = "drain-timeout", .kind = .opt, .docv = "SECONDS", .absent = "2", .doc = "On SIGINT/SIGTERM, how long the uplink queue may take to empty after receiving stops; what is left is dropped." },
        .{ .long = "verbose", .short = 'v', .kind = .flag_all, .doc = "Log more: once for info (uplinks), twice for debug." },
    },
};

pub const cmd: argv.Command = .{
    .name = "lorawan",
    .doc = "Basic LoRaWAN network server (without join server and RPC)",
    .exits = &exits,
    .children = &.{&serve_cmd},
};

pub const ListenOption = union(enum) { address: Listen, fd_name: []const u8 };

pub const ServeArgs = struct {
    listen: ListenOption,
    config: udp_listener.Config,
    handover_dir: ?[]const u8,
    drain_timeout_s: f64,
    verbosity: usize,
};

/// The serve term: conversions in the OCaml term order, then the listen
/// checks. `error.Usage` leaves the message in `m.message`.
pub fn serveArgs(m: *argv.Matches) argv.Matches.Error!ServeArgs {
    const d = udp_listener.default_config;
    const listen = try m.single(opt.udp_listen, {}, listenConv);
    const listen_fd = try m.single(opt.udp_listen_fd, {}, stringConv);
    const recv_buffer = try m.single(opt.udp_recv_buffer, @as(?i64, Gwmp.max_datagram_bytes), positiveInt);
    const queue = try m.single(opt.udp_queue, @as(?i64, null), positiveInt);
    const gateway_timeout = try m.single(opt.gateway_timeout, {}, positiveSeconds);
    const gateways = try m.all(opt.gateway, {}, gatewayConv);
    const handover_dir = try m.single(opt.handover_dir, {}, stringConv);
    const drain = try m.single(opt.drain_timeout, {}, positiveSeconds);
    const verbosity = try m.flagCount(opt.verbose);
    const listen_option: ListenOption = if (listen) |l| blk: {
        if (listen_fd != null) {
            m.message = "options --udp-listen and --udp-listen-fd are exclusive";
            return error.Usage;
        }
        break :blk .{ .address = l };
    } else if (listen_fd) |name| .{ .fd_name = name } else {
        m.message = "required option --udp-listen or --udp-listen-fd is missing";
        return error.Usage;
    };
    var config = d;
    // A queue bound past u32 cannot be allocated anyway.
    config.recv_buffer_bytes = if (recv_buffer) |v| @intCast(v) else d.recv_buffer_bytes;
    config.queue_capacity = if (queue) |v| std.math.cast(u32, v) orelse std.math.maxInt(u32) else d.queue_capacity;
    config.gateway_timeout_s = gateway_timeout orelse d.gateway_timeout_s;
    config.allowlist = if (gateways.len == 0) null else gateways;
    return .{
        .listen = listen_option,
        .config = config,
        .handover_dir = handover_dir,
        .drain_timeout_s = drain orelse 2,
        .verbosity = verbosity,
    };
}

// ---------------------------------------------------------------- logging

fn setupLogs(verbosity: usize) void {
    logger.setLevel(switch (verbosity) {
        0 => .warn,
        1 => .info,
        else => .debug,
    });
}

fn logf(comptime level: logger.Level, event: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) < @backingInt(logger.currentLevel())) return;
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    switch (level) {
        .debug => logger.debug(log_source, event, text, .{}),
        .info => logger.info(log_source, event, text, .{}),
        .warn => logger.warn(log_source, event, text, .{}),
        .err => logger.err(log_source, event, text, .{}),
    }
}

const Hex = struct {
    bytes: []const u8,
    pub fn format(self: Hex, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.bytes) |b| try w.print("{x:0>2}", .{b});
    }
};

/// `rx_modulation_to_string`.
fn writeModulation(w: *std.Io.Writer, m: Json.RxModulation) std.Io.Writer.Error!void {
    switch (m) {
        .rx_lora => |l| {
            var b: [64]u8 = undefined;
            try w.print("{f} {s} SNR {s} dB", .{ l.data_rate, l.coding_rate.toString(), cfloat(&b, "%.1f", l.lsnr) });
        },
        .rx_fsk => |f| try w.print("FSK {d} bit/s", .{f.bitrate}),
    }
}

fn crcString(s: Json.CrcStatus) []const u8 {
    return switch (s) {
        .crc_ok => "CRC ok",
        .crc_bad => "CRC bad",
        .no_crc => "no CRC",
    };
}

/// One rxpk line: "gateway EUI rxpk[i]: F MHz MOD RSSI R dBm CRC, N bytes".
pub fn writeRxpk(w: *std.Io.Writer, eui: []const u8, i: usize, r: Json.Rxpk) std.Io.Writer.Error!void {
    var b: [64]u8 = undefined;
    try w.print("gateway {s} rxpk[{d}]: {s} MHz ", .{ eui, i, cfloat(&b, "%.9g", r.freq) });
    try writeModulation(w, r.modulation);
    try w.print(" RSSI {d} dBm {s}, {d} bytes", .{ r.rssi, crcString(r.stat), r.data.len });
}

const Rxpks = struct {
    eui: []const u8,
    i: usize,
    r: Json.Rxpk,
    pub fn format(self: Rxpks, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return writeRxpk(w, self.eui, self.i, self.r);
    }
};

fn logPushData(eui: []const u8, from: []const u8, p: Json.PushData) void {
    logf(.info, "push_data", "PUSH_DATA from gateway {s} at {s}: {d} rxpk{s}", .{ eui, from, p.rxpk.len, if (p.stat != null) ", stat" else "" });
    for (p.rxpk, 0..) |r, i| {
        logf(.info, "rxpk", "{f}", .{Rxpks{ .eui = eui, .i = i, .r = r }});
        logf(.debug, "rxpk_payload", "gateway {s} rxpk[{d}] payload: {f}", .{ eui, i, Hex{ .bytes = r.data } });
    }
}

/// `consume`: decodes and logs one uplink; failures are counted.
pub fn consume(gpa: Allocator, decode_failures: *u64, uplink: S.Uplink) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var from_buf: [64]u8 = undefined;
    switch (uplink) {
        .push_data => |u| {
            const hex = u.gateway.toHex();
            const from = std.fmt.bufPrint(&from_buf, "{f}", .{u.source}) catch "?";
            switch (Json.decodePushData(arena, u.json) catch return) {
                .ok => |p| logPushData(&hex, from, p),
                .err => |e| failed(decode_failures, "PUSH_DATA", &hex, e),
            }
        },
        .tx_ack => |u| {
            const hex = u.gateway.toHex();
            const from = std.fmt.bufPrint(&from_buf, "{f}", .{u.source}) catch "?";
            switch (Json.decodeTxAck(arena, u.json) catch return) {
                .ok => |ack| switch (ack) {
                    .no_error => logf(.info, "tx_ack", "TX_ACK from gateway {s} at {s}: NONE", .{ &hex, from }),
                    else => logf(.warn, "tx_ack_failed", "TX_ACK from gateway {s} at {s}: downlink failed: {s}", .{ &hex, from, ack.toString() }),
                },
                .err => |e| failed(decode_failures, "TX_ACK", &hex, e),
            }
        },
    }
}

fn failed(decode_failures: *u64, kind: []const u8, eui: []const u8, e: Json.Error) void {
    decode_failures.* += 1;
    logf(.debug, "undecodable_json", "{s} from gateway {s}: undecodable JSON ({d} failures so far): {f}", .{ kind, eui, decode_failures.*, e });
}

// ---------------------------------------------------------------- serving

const lock_poll_ns = 10 * std.time.ns_per_ms;
const drain_poll_ns = std.time.ns_per_ms;

const Phase = enum { standby, active, draining, finished };

const Server = struct {
    gpa: Allocator,
    loop: uv.Loop,
    runtime: *uv_runtime.Runtime,
    config: udp_listener.Config,
    drain_timeout_s: f64,
    handover_dir: ?[]const u8,
    notifier: *systemd.Notifier,
    fd: c_int,
    lock: ?handover.Lock = null,
    listener: ?*udp_listener.Listener = null,
    phase: Phase = .standby,
    signal_storage: [2]uv.Signal.Storage = undefined,
    signals: [2]?uv.Signal = .{ null, null },
    timer: core.Clock.Timer = .{ .task = .{ .run = onTimer } },
    taker: core.Stream(udp_listener.QueuedUplink).Taker = .{ .task = .{ .run = onUplink } },
    decode_failures: u64 = 0,
    drain_deadline_ns: u64 = 0,
    /// Where the socket listens, for the listener log events.
    endpoint: Endpoint,
    /// Set by `fail`, which has logged the reason: the exit code is then 1.
    failed: bool = false,

    fn clock(self: *Server) core.Clock {
        return self.runtime.clock();
    }

    fn startSignals(self: *Server) !void {
        for (&self.signals, &self.signal_storage, [_]c_int{ @backingInt(std.c.SIG.INT), @backingInt(std.c.SIG.TERM) }) |*signal, *storage, signum| {
            const s = try uv.Signal.init(storage, self.loop);
            signal.* = s;
            s.setData(self);
            try s.start(onSignal, signum);
        }
    }

    fn onSignal(signal: *uv.Signal, _: c_int) void {
        const self = signal.getData(Server) orelse return;
        self.interrupt();
    }

    /// SIGINT/SIGTERM.
    fn interrupt(self: *Server) void {
        switch (self.phase) {
            .standby => {
                self.clock().cancel(&self.timer);
                self.notifier.notify(&.{sd.stopping});
                logf(.info, "stopping", "stopping in standby", .{});
                self.finish();
            },
            .active => self.beginDrain(),
            .draining, .finished => {},
        }
    }

    fn makeListener(self: *Server, session: ?S.Session) !void {
        self.listener = udp_listener.Listener.ofSocket(self.gpa, self.loop, self.config, .{
            .queue = &self.runtime.queue,
            .clock = self.clock(),
        }, session, self.fd) catch |err| {
            self.endpoint.logFailed("could not start the lorawan udp listener", @errorName(err));
            return err;
        };
        self.endpoint.logStarted();
    }

    fn start(self: *Server) !void {
        try self.startSignals();
        if (self.handover_dir) |dir| {
            var failure: unix.Error = undefined;
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            self.lock = handover.Lock.open(dir, &failure, &path_buf) orelse {
                var reason: [256]u8 = undefined;
                logger.err(log_source, "handover_lock_failed", "could not open the handover lock", .{
                    .handover_dir = dir,
                    .reason = std.fmt.bufPrint(&reason, "{f}", .{failure}) catch failure.message(),
                });
                return self.fail();
            };
            self.notifier.notifyStatus(&.{sd.ready}, "standby");
            logf(.info, "standby", "standby: waiting for the lock on {s}/active.lock", .{dir});
            self.pollLock();
        } else {
            // Without --handover-dir the process is active at once and
            // writes no snapshot (single-instance behaviour).
            self.makeListener(null) catch return self.fail();
            self.becomeActive(&.{sd.ready});
        }
    }

    /// Ends serving with exit code 1; the caller has logged why.
    fn fail(self: *Server) void {
        self.failed = true;
        self.finish();
    }

    fn pollLock(self: *Server) void {
        if (self.lock.?.tryLock()) {
            const session = self.loadSession();
            self.makeListener(session) catch {
                if (session) |s| {
                    var owned = s;
                    owned.deinit();
                }
                return self.fail();
            };
            self.becomeActive(&.{});
            return;
        }
        self.clock().sleep(&self.timer, lock_poll_ns);
    }

    fn onTimer(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Server = @fieldParentPtr("timer", timer);
        switch (self.phase) {
            .standby => self.pollLock(),
            .draining => self.checkDrain(),
            .active, .finished => {},
        }
    }

    fn becomeActive(self: *Server, extra: []const sd.Message) void {
        self.phase = .active;
        self.notifier.notifyStatus(extra, "active");
        logf(.info, "active", "active", .{});
        self.listener.?.run() catch |err| {
            self.endpoint.logFailed("could not start receiving on the lorawan udp listener", @errorName(err));
            return self.fail();
        };
        self.takeUplinks();
    }

    fn takeUplinks(self: *Server) void {
        const listener = self.listener.?;
        while (listener.uplinks.take(&self.taker)) |item| self.handle(item);
    }

    fn handle(self: *Server, item: udp_listener.QueuedUplink) void {
        defer item.deinit(self.gpa);
        consume(self.gpa, &self.decode_failures, item.uplink);
    }

    fn onUplink(task: *core.Task) void {
        const taker: *core.Stream(udp_listener.QueuedUplink).Taker = @fieldParentPtr("task", task);
        const self: *Server = @fieldParentPtr("taker", taker);
        self.handle(taker.item);
        if (self.phase == .active or self.phase == .draining) self.takeUplinks();
    }

    fn queued(self: *Server) usize {
        var n = self.listener.?.uplinks.length();
        if (self.taker.task.queued) n += 1;
        return n;
    }

    /// Stop receiving (datagrams not yet read stay in the kernel queue for
    /// a successor) and let the consumer empty the queue.
    fn beginDrain(self: *Server) void {
        self.phase = .draining;
        self.listener.?.stop();
        self.notifier.notifyStatus(&.{sd.stopping}, "draining");
        logf(.info, "draining", "draining: {d} queued uplink(s)", .{self.queued()});
        const ns = self.drain_timeout_s * 1e9;
        const span: u64 = if (ns >= 1.8e19) std.math.maxInt(u64) else @intFromFloat(ns);
        self.drain_deadline_ns = self.clock().now() +| span;
        self.checkDrain();
    }

    fn checkDrain(self: *Server) void {
        if (self.queued() > 0 and self.clock().now() < self.drain_deadline_ns) {
            self.clock().sleep(&self.timer, drain_poll_ns);
            return;
        }
        const left = self.queued();
        if (left > 0) {
            var b: [64]u8 = undefined;
            logf(.warn, "drain_timeout", "drain timeout ({s}s): {d} queued uplink(s) dropped", .{ cfloat(&b, "%g", self.drain_timeout_s), left });
        }
        if (self.listener.?.uplinks.withdrawTaker(&self.taker)) |item| item.deinit(self.gpa);
        if (self.handover_dir) |dir| {
            self.saveSnapshot(dir);
            logf(.info, "stopping", "releasing the lock and stopping", .{});
        } else {
            logf(.info, "stopping", "stopping on signal", .{});
        }
        self.finish();
    }

    /// Closes every handle; `uv_run` returns once they are closed.
    fn finish(self: *Server) void {
        if (self.phase == .finished) return;
        self.phase = .finished;
        self.clock().cancel(&self.timer);
        if (self.listener) |l| {
            _ = l.uplinks.withdrawTaker(&self.taker);
            l.destroy();
            self.listener = null;
        }
        if (self.lock) |*l| l.release();
        for (self.signals) |signal| if (signal) |s| s.close(null);
        self.runtime.close(null);
    }

    fn nowNs(self: *Server) S.Time {
        return @intCast(self.clock().now());
    }

    /// Gateway snapshot (ADR-0003, decision 5): a missing, unreadable,
    /// invalid or foreign snapshot never stops the server.
    fn loadSession(self: *Server) ?S.Session {
        const dir = self.handover_dir.?;
        var session = udp_listener.newSession(self.gpa, self.config) catch return null;
        const text = switch (handover.readSnapshot(self.gpa, dir) catch return session) {
            .none => {
                logf(.info, "snapshot_missing", "no gateway snapshot in {s}", .{dir});
                return session;
            },
            .err => |m| {
                logf(.warn, "snapshot_discarded", "gateway snapshot discarded: {s}", .{m.text()});
                return session;
            },
            .some => |t| t,
        };
        defer self.gpa.free(text);
        const snapshot = switch (gateway_snapshot.decode(self.gpa, text) catch return session) {
            .ok => |s| s,
            .err => |e| {
                logf(.warn, "snapshot_discarded", "gateway snapshot discarded: {f}", .{e});
                return session;
            },
        };
        defer snapshot.deinit(self.gpa);
        var id_buf: [64]u8 = undefined;
        const mine = handover.bootId(&id_buf);
        if (mine.len == 0) {
            logf(.warn, "snapshot_discarded", "gateway snapshot discarded: this boot's ID is unknown", .{});
            return session;
        }
        if (!std.mem.eql(u8, snapshot.boot_id, mine)) {
            logf(.warn, "snapshot_discarded", "gateway snapshot discarded: written in another boot", .{});
            return session;
        }
        const st = session.restore(self.nowNs(), snapshot.entries) catch return session;
        logf(.info, "snapshot_restored", "restored {d} gateway(s) from the snapshot ({d} not allowed, {d} stale, {d} over the table bound, {d} from the future, {d} duplicate)", .{ st.restored, st.not_allowed, st.stale, st.over_bound, st.future, st.duplicates });
        return session;
    }

    fn saveSnapshot(self: *Server, dir: []const u8) void {
        var id_buf: [64]u8 = undefined;
        const boot_id = handover.bootId(&id_buf);
        if (boot_id.len == 0) {
            logf(.err, "snapshot_not_written", "boot ID unknown; gateway snapshot not written", .{});
            return;
        }
        const entries = self.listener.?.session.exportEntries(self.gpa, self.nowNs()) catch {
            logf(.err, "snapshot_not_written", "gateway snapshot not written: out of memory", .{});
            return;
        };
        defer self.gpa.free(entries);
        const contents = gateway_snapshot.encode(self.gpa, boot_id, entries) catch {
            logf(.err, "snapshot_not_written", "gateway snapshot not written: out of memory", .{});
            return;
        };
        defer self.gpa.free(contents);
        var msg: handover.Message = .{};
        if (handover.writeSnapshot(dir, contents, &msg)) {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            logf(.info, "snapshot_written", "wrote {d} gateway(s) to {s}", .{ entries.len, handover.snapshotFile(&path_buf, dir) catch dir });
        } else {
            logf(.err, "snapshot_not_written", "gateway snapshot not written: {s}", .{msg.text()});
        }
    }
};

/// Binds a datagram socket like `Eio.Net.datagram_socket` (no address
/// reuse). On failure, `failure` holds the failed call and its errno.
fn bindSocket(l: Listen, failure: *unix.Error) ?c_int {
    var storage: std.c.sockaddr.storage = std.mem.zeroes(std.c.sockaddr.storage);
    var len: std.c.socklen_t = undefined;
    const family: c_uint = switch (l.ip) {
        .v4 => |a| blk: {
            const sin: *std.c.sockaddr.in = @ptrCast(@alignCast(&storage));
            sin.* = .{ .port = std.mem.nativeToBig(u16, l.port), .addr = @bitCast(a) };
            len = @sizeOf(std.c.sockaddr.in);
            break :blk std.c.AF.INET;
        },
        .v6 => blk: {
            const sin6: *std.c.sockaddr.in6 = @ptrCast(@alignCast(&storage));
            var bytes: [16]u8 = undefined;
            _ = l.ip.octets(&bytes);
            sin6.* = .{ .port = std.mem.nativeToBig(u16, l.port), .flowinfo = 0, .addr = bytes, .scope_id = 0 };
            len = @sizeOf(std.c.sockaddr.in6);
            break :blk std.c.AF.INET6;
        },
    };
    const fd = std.c.socket(family, std.c.SOCK.DGRAM | std.c.SOCK.CLOEXEC, 0);
    if (fd < 0) {
        failure.* = unix.Error.last("socket", "");
        return null;
    }
    if (std.c.bind(fd, @ptrCast(&storage), len) != 0) {
        failure.* = unix.Error.last("bind", "");
        _ = std.c.close(fd);
        return null;
    }
    return fd;
}

/// The listening address in the listener log events: a bound address and
/// port, or an inherited socket's name and, when known, its address.
const Endpoint = struct {
    bind_address: ?[]const u8 = null,
    port: ?u16 = null,
    fd_name: ?[]const u8 = null,

    fn ofListen(buf: *[64]u8, l: Listen) Endpoint {
        return .{ .bind_address = std.fmt.bufPrint(buf, "{f}", .{l.ip}) catch "?", .port = l.port };
    }

    fn logStarted(self: Endpoint) void {
        logger.info(log_source, "listener_started", "lorawan udp listener started", .{
            .bind_address = self.bind_address,
            .port = self.port,
            .fd_name = self.fd_name,
        });
    }

    fn logFailed(self: Endpoint, message: []const u8, reason: []const u8) void {
        logger.err(log_source, "listener_failed", message, .{
            .bind_address = self.bind_address,
            .port = self.port,
            .fd_name = self.fd_name,
            .reason = reason,
        });
    }
};

fn logAllowlist(config: udp_listener.Config) void {
    const set = config.allowlist orelse {
        logf(.warn, "allow_all", "no --gateway given: every gateway is accepted (GWMP has no authentication; use --gateway EUI on non-loopback addresses)", .{});
        return;
    };
    // `Gateway_set.elements`: distinct EUIs in increasing order.
    var sorted: [256]Gwmp.GatewayEui = undefined;
    var n: usize = 0;
    for (set) |e| {
        const seen = for (sorted[0..n]) |s| {
            if (std.mem.eql(u8, &s.toHex(), &e.toHex())) break true;
        } else false;
        if (!seen and n < sorted.len) {
            sorted[n] = e;
            n += 1;
        }
    }
    std.mem.sort(Gwmp.GatewayEui, sorted[0..n], {}, struct {
        fn lt(_: void, a: Gwmp.GatewayEui, b: Gwmp.GatewayEui) bool {
            return std.mem.order(u8, &a.toHex(), &b.toHex()) == .lt;
        }
    }.lt);
    var text: [256 * 18]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    for (sorted[0..n], 0..) |e, i| {
        if (i > 0) w.writeAll(", ") catch {};
        w.writeAll(&e.toHex()) catch {};
    }
    logf(.info, "allowlist", "accepting {d} gateway(s): {s}", .{ n, w.buffered() });
}

/// `run_serve`: 0 after a signal, 1 after a bind or runtime failure, an
/// unusable inherited socket or a bad handover directory.
pub fn runServe(gpa: Allocator, args: ServeArgs) u8 {
    setupLogs(args.verbosity);
    var notifier = systemd.Notifier.init();
    defer notifier.deinit();
    if (args.handover_dir) |dir| {
        var msg: handover.Message = .{};
        if (!handover.checkDir(dir, &msg)) {
            logger.err(log_source, "invalid_handover_dir", "the handover directory cannot be used", .{
                .handover_dir = dir,
                .reason = msg.text(),
            });
            return 1;
        }
    }
    var address_buf: [64]u8 = undefined;
    const fd, const endpoint = switch (args.listen) {
        .address => |l| blk: {
            const endpoint = Endpoint.ofListen(&address_buf, l);
            var failure: unix.Error = undefined;
            const fd = bindSocket(l, &failure) orelse {
                endpoint.logFailed("could not bind the lorawan udp socket; is the port in use?", failure.message());
                return 1;
            };
            break :blk .{ fd, endpoint };
        },
        .fd_name => |name| switch (systemd.takeListenFd(name)) {
            .ok => |inherited| blk: {
                var endpoint: Endpoint = if (listenOfSockaddr(&inherited.address)) |l| Endpoint.ofListen(&address_buf, l) else .{};
                endpoint.fd_name = name;
                break :blk .{ inherited.fd, endpoint };
            },
            .err => |m| {
                (Endpoint{ .fd_name = name }).logFailed("could not use the inherited lorawan udp socket", m.text());
                return 1;
            },
        },
    };
    // The process owns the socket (systemd keeps its own copy).
    defer _ = std.c.close(fd);
    logAllowlist(args.config);

    var loop_storage: uv.Loop.Storage = undefined;
    const loop = uv.Loop.init(&loop_storage) catch |err| {
        logger.err(log_source, "startup_failed", "event loop setup failed", .{ .error_name = @errorName(err) });
        return 1;
    };
    defer loop.close() catch {};
    var runtime: uv_runtime.Runtime = undefined;
    runtime.init(loop) catch |err| {
        logger.err(log_source, "startup_failed", "event loop setup failed", .{ .error_name = @errorName(err) });
        return 1;
    };
    var server: Server = .{
        .gpa = gpa,
        .loop = loop,
        .runtime = &runtime,
        .config = args.config,
        .drain_timeout_s = args.drain_timeout_s,
        .handover_dir = args.handover_dir,
        .notifier = &notifier,
        .fd = fd,
        .endpoint = endpoint,
    };
    server.start() catch |err| {
        logger.err(log_source, "startup_failed", "could not start serving", .{ .error_name = @errorName(err) });
        server.fail();
    };
    loop.run(.default) catch {};
    return if (server.failed) 1 else 0;
}

// PORT STATUS
// source: bin/lns-basic/command.ml
// status: complete
// divergences: logs are the JSON records of `logger` (the OCaml text is the
//   `message`); startup and listener failures, and the listening address,
//   are `listener_started`/`listener_failed`/`startup_failed` log events
//   instead of OCaml's `lorawan: …` stderr lines; at most 256 distinct EUIs are listed in the
//   "accepting" log line; help says `$(mname) lns serve` (the program name)
//   instead of the hard-coded `cli lns serve`
