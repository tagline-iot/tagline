//! The Station listener on libuv: `create`, `run`, `handle`, `serve_data`,
//! `enqueue`, `confirm`, `send`/`sender`, counts and `render_metrics` of
//! lib/basic_station_server/basic_station_server.ml.
//!
//! One loop thread. Each connection is a state machine fed by its
//! transport's read callback; the OCaml fibers map as follows:
//! - the handshake (`Timeout.run_exn`): a `Clock.Timer` armed at accept,
//!   disarmed once `router_config` is sent;
//! - the reader: `process`, which parses every buffered frame in order and
//!   pauses while `submit_uplink` is pending (`Submission`);
//! - the writer: a `RunQueue` task (`writer_task`) that writes one queued
//!   item whenever the transport has drained, so enqueues made while input
//!   is processed are written after it, as Eio schedules them;
//! - replacement and service cancellation: `finish` on the other
//!   connection.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Bs = @import("lorawan").basic_station;
const G = @import("lorawan").gateway_core;
const core = @import("async");
const uv = @import("uv");
const logger = @import("../../../lib/logger.zig");
const root = @import("../station_server.zig");
const Policy = @import("policy.zig");
const WssBase = @import("wss_base.zig");
const Ws = @import("websocket.zig");
const Http = @import("upgrade_request.zig");

const Termination = root.Termination;
const Error = root.Error;
const count = root.count;
const max_int: u62 = std.math.maxInt(u62);

const Service = @This();

pub const Security = union(enum) {
    wss: uv.TlsServer,
    loopback_plaintext,
};

pub const Config = struct {
    /// An IPv4 or IPv6 literal.
    bind_address: [:0]const u8,
    bind_port: u16,
    security: Security,
    public_wss_base: []const u8,
    mux: u64,
    max_frame_bytes: usize,
    max_connections: usize,
    outbound_capacity: usize,
    pending_capacity: usize,
    handshake_timeout_s: f64,
};

/// A router configuration and its DR table, borrowed for the call.
pub const RouterSetup = struct { config: Bs.RouterConfig, data_rates: []const Bs.DataRate };

/// A callback completed after an asynchronous Store read. The setup only
/// needs to remain valid until `complete` returns.
pub const RouterAdmission = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?RouterSetup) void,
};
pub const RouterAdmissionRequest = struct {
    context: *anyopaque,
    request: *const fn (*anyopaque, u64, RouterAdmission) void,
};

/// Runs once per confirmed downlink (OCaml `on_confirm`).
pub const Confirm = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) void,
};

/// An uplink handed to `submit_uplink`. Call `done` now or later; reading
/// on that connection pauses until then. When the connection ends first,
/// `cancel` fires and the submission must not be touched afterwards.
pub const Submission = struct {
    uplink: G.Uplink,
    cancel: core.Cancel = .{},
    conn: *Connection,
    completed: bool = false,

    pub fn done(self: *Submission) void {
        if (self.completed or self.cancel.canceled) return;
        self.completed = true;
        self.conn.submitted();
    }
};

pub const Callbacks = struct {
    context: *anyopaque,
    outcome_context: ?*anyopaque = null,
    message_context: ?*anyopaque = null,
    authentication: root.Authentication,
    authenticate: *const fn (*anyopaque, bearer: []const u8) ?u64,
    router_config: *const fn (*anyopaque, router: u64) ?RouterSetup,
    router_config_async: ?RouterAdmissionRequest = null,
    submit_uplink: *const fn (*anyopaque, *Submission) void,
    on_message: *const fn (*anyopaque, router: u64, Bs.Incoming) void,
    on_outcome: *const fn (*anyopaque, router: u64, diid: i64, root.Outcome) void,
    on_confirmed_async: ?*const fn (*anyopaque, router: u64, diid: i64, root.Outcome, Confirm) void = null,
    on_close: *const fn (*anyopaque, router: ?u64, Termination) void,
};

/// A connection's byte stream. `Service.adopt` takes one (tests); accepted
/// sockets use `uv.Tcp`. Implementations report through
/// `Connection.received`, `drained`, `shutdownDone` and `transportClosed`.
pub const Transport = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read_start: *const fn (*anyopaque, *Connection) void,
        read_stop: *const fn (*anyopaque) void,
        write: *const fn (*anyopaque, []const u8) bool,
        unflushed: *const fn (*anyopaque) usize,
        shutdown: *const fn (*anyopaque, *Connection) void,
        peer_certificate: *const fn (*anyopaque, []u8) ?[]const u8,
        close: *const fn (*anyopaque, *Connection) void,
    };
};

const Retired = enum { duplicate, expired };

const PendingEntry = struct {
    diid: i64,
    handoff_deadline: ?i64,
    expires: i64,
    on_confirm: ?Confirm,
    writing: bool = false,
    /// Held by the pending map and by the queued item.
    refs: u2 = 2,
};

const Item = struct { entry: ?*PendingEntry, content: []u8 };

const http_bytes = 8192;

gpa: Allocator,
config: Config,
callbacks: Callbacks,
on_transmit_ready: ?*const fn (*anyopaque, u64) void,
queue: *core.RunQueue,
clock: core.Clock,
wall_now: *const fn () f64,
utc_gps_offset_s: i64,
timeout_ns: u64,
base: WssBase,
listener: ?uv.TcpListener = null,
port: u16 = 0,
stopped: bool = false,
work_changed: core.Condition,
ingress_work: usize = 0,
admission_work: usize = 0,
outbound_work: usize = 0,
/// Accepted connections not yet closed (`run`'s `connections`).
connections: std.ArrayList(*Connection) = .empty,
active_connections: usize = 0,
queue_drops: u62 = 0,
downlinks_sent: u62 = 0,
malformed_messages: u62 = 0,
confirmed: u62 = 0,
/// Most recently updated first, as the OCaml association list.
closures: std.ArrayList(struct { termination: Termination, value: u62 }) = .empty,
confirmations: root.ConfirmationCounts = .{},
unsupported_messages: u62 = 0,
rejected_uplinks: u62 = 0,
received_uplinks: u62 = 0,
dropped_timesync: u62 = 0,
active: Policy.Routes(*Connection) = .empty,
next_serial: u64 = 1,

/// `validate`: `error.InvalidArgument` where OCaml raises it.
pub fn validate(config: Config) error{InvalidArgument}!void {
    if (config.max_frame_bytes == 0 or config.max_connections == 0 or
        config.outbound_capacity == 0 or config.pending_capacity == 0) return error.InvalidArgument;
    if (config.max_frame_bytes > std.math.maxInt(i63)) return error.InvalidArgument;
    const timeout_ns = config.handshake_timeout_s * 1e9;
    if (!(timeout_ns >= 1 and timeout_ns < 0x1p63)) return error.InvalidArgument;
    switch (config.security) {
        // The shim's server context never renegotiates or accepts early data.
        .wss => {},
        .loopback_plaintext => if (!loopback(config.bind_address)) return error.InvalidArgument,
    }
    if (!WssBase.valid(config.public_wss_base)) return error.InvalidArgument;
}

/// 127.0.0.0/8 or ::1.
fn loopback(address: []const u8) bool {
    if (std.Io.net.Ip4Address.parse(address, 0)) |ip| return ip.bytes[0] == 127 else |_| {}
    if (std.Io.net.Ip6Address.parse(address, 0)) |ip| {
        const one: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        return std.mem.eql(u8, &ip.bytes, &one);
    } else |_| {}
    return false;
}

pub const Options = struct {
    queue: *core.RunQueue,
    clock: core.Clock,
    wall_now: *const fn () f64,
    utc_gps_offset_s: i64 = 18,
    on_transmit_ready: ?*const fn (*anyopaque, u64) void = null,
};

/// `create`: validates and binds. `loop` is null for a service that only
/// adopts transports (tests). The service must not move afterwards.
pub fn init(self: *Service, gpa: Allocator, loop: ?uv.Loop, config: Config, callbacks: Callbacks, options: Options) (Allocator.Error || error{ InvalidArgument, Uv })!void {
    try validate(config);
    self.* = .{
        .gpa = gpa,
        .config = config,
        .callbacks = callbacks,
        .on_transmit_ready = options.on_transmit_ready,
        .queue = options.queue,
        .clock = options.clock,
        .wall_now = options.wall_now,
        .utc_gps_offset_s = options.utc_gps_offset_s,
        .timeout_ns = @intFromFloat(config.handshake_timeout_s * 1e9),
        .base = try WssBase.parse(gpa, config.public_wss_base),
        .work_changed = .init(options.queue),
    };
    errdefer self.base.deinit(gpa);
    if (loop) |l| {
        const tls: ?uv.TlsServer = switch (config.security) {
            .wss => |t| t,
            .loopback_plaintext => null,
        };
        const backlog: c_int = @intCast(@min(config.max_connections, std.math.maxInt(c_int)));
        const listener = uv.listenTcp(l, config.bind_address, config.bind_port, backlog, tls, onAccept) catch return error.Uv;
        errdefer listener.close(null);
        listener.setData(self);
        self.port = listener.port() catch return error.Uv;
        self.listener = listener;
    }
}

/// Every connection must have closed (`cancel`, then run the loop).
pub fn deinit(self: *Service) void {
    std.debug.assert(self.connections.items.len == 0);
    std.debug.assert(self.admission_work == 0);
    self.connections.deinit(self.gpa);
    self.closures.deinit(self.gpa);
    self.active.deinit(self.gpa);
    self.base.deinit(self.gpa);
}

pub fn listeningPort(self: *const Service) u16 {
    return self.port;
}

fn closeListener(self: *Service) void {
    if (self.listener) |l| {
        self.listener = null;
        l.close(null);
    }
}

/// `stop_accepting`: closes the listener; connections continue.
pub fn stopAccepting(self: *Service) void {
    self.stopped = true;
    self.closeListener();
}

/// The end of `run` (its fiber cancelled): every connection terminates
/// `Cancelled`.
pub fn cancel(self: *Service) void {
    self.stopAccepting();
    var i = self.connections.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= self.connections.items.len) continue;
        self.connections.items[i].finish(.cancelled);
    }
}

pub fn stopping(self: *const Service) bool {
    return self.stopped;
}

/// `await_ingress`/`await_outbound`: wait on `work_changed` while these
/// are non-zero.
pub fn ingressWork(self: *const Service) usize {
    return self.ingress_work;
}

/// True after cancellation has closed every connection and completed all
/// ingress and outbound submissions. Useful before `deinit`.
pub fn drained(self: *const Service) bool {
    return self.connections.items.len == 0 and self.ingress_work == 0 and self.admission_work == 0 and self.outbound_work == 0;
}

pub fn outboundWork(self: *const Service) usize {
    return self.outbound_work;
}

fn onAccept(tcp: *uv.Tcp, status: c_int) void {
    if (status < 0) return;
    const self = tcp.getData(Service).?;
    const transport = self.gpa.create(StreamTransport) catch return tcp.close(null);
    transport.* = .{ .stream = tcp.*, .gpa = self.gpa };
    tcp.setData(transport);
    if (!self.admit(transport.transport())) transport.release();
}

/// `run`'s accept loop body for an externally supplied transport. False
/// when the service refused it (stopping or at capacity): the caller then
/// closes the transport itself.
pub fn adopt(self: *Service, transport: Transport) bool {
    return self.admit(transport);
}

fn admit(self: *Service, transport: Transport) bool {
    if (self.stopped) return false;
    if (self.connections.items.len >= self.config.max_connections) {
        self.recordClose(null, .{ .rejected = .connection_limit });
        return false;
    }
    const conn = Connection.create(self, transport) catch return false;
    self.connections.append(self.gpa, conn) catch {
        conn.destroy();
        return false;
    };
    conn.start();
    return true;
}

fn removeConnection(self: *Service, conn: *Connection) void {
    for (self.connections.items, 0..) |c, i| {
        if (c == conn) {
            _ = self.connections.swapRemove(i);
            return;
        }
    }
}

fn monoMs(self: *const Service) i64 {
    return @intCast(self.clock.now() / std.time.ns_per_ms);
}

/// Counts a close by `reason`, most recent reason first. A reason already
/// listed is counted in place, without allocating. One seen for the first
/// time needs room in the list: without memory that one close goes
/// uncounted, as the metrics text has no line for it.
fn recordClose(self: *Service, router: ?u64, reason: Termination) void {
    const items = self.closures.items;
    for (items, 0..) |*entry, i| {
        if (entry.termination.eql(reason)) {
            entry.value = count(entry.value);
            std.mem.rotate(@TypeOf(items[0]), items[0 .. i + 1], i);
            break;
        }
    } else self.closures.insert(self.gpa, 0, .{ .termination = reason, .value = count(0) }) catch {};
    self.callbacks.on_close(self.callbacks.context, router, reason);
}

fn dropOutbound(self: *Service, n: usize) void {
    self.queue_drops += @intCast(@min(n, max_int - self.queue_drops));
}

fn finishOutbound(self: *Service, n: usize) void {
    self.outbound_work -= n;
    self.work_changed.broadcast();
}

// ------------------------------------------------------------------ senders

/// A handle on one installed connection. It refuses once that connection
/// closed or was replaced.
pub const Sender = struct {
    service: *Service,
    router: u64,
    serial: u64,

    fn connection(self: Sender) ?*Connection {
        const conn = self.service.active.find(self.router) orelse return null;
        if (conn.serial != self.serial or conn.closing) return null;
        return conn;
    }

    /// `sender_data_rates`: empty once the connection is gone.
    pub fn dataRates(self: Sender) []const Bs.DataRate {
        const conn = self.connection() orelse return &.{};
        return conn.data_rates;
    }

    pub const Options = struct {
        handoff_deadline_mono_ms: ?i64 = null,
        expires_mono_ms: ?i64 = null,
        on_confirm: ?Confirm = null,
    };

    /// `send_via`.
    pub fn send(self: Sender, options: Sender.Options, message: root.Outbound) (Allocator.Error || root.SendError)!void {
        const conn = self.connection() orelse return error.Offline;
        return conn.enqueue(options, message);
    }
};

pub fn sender(self: *Service, router: u64) ?Sender {
    const conn = self.active.find(router) orelse return null;
    if (conn.closing) return null;
    return .{ .service = self, .router = router, .serial = conn.serial };
}

pub fn send(self: *Service, router: u64, message: root.Outbound) (Allocator.Error || root.SendError)!void {
    const s = self.sender(router) orelse return error.Offline;
    return s.send(.{}, message);
}

pub fn confirmationCounts(self: *const Service) root.ConfirmationCounts {
    return self.confirmations;
}

pub fn ingressCounts(self: *const Service) root.IngressCounts {
    return .{
        .unsupported_messages = self.unsupported_messages,
        .rejected_uplinks = self.rejected_uplinks,
        .dropped_timesync = self.dropped_timesync,
    };
}

pub fn successfulUplinks(self: *const Service) u62 {
    return self.received_uplinks;
}

pub fn activeConnections(self: *const Service) usize {
    return self.active_connections;
}

/// `render_metrics`: Prometheus text, byte for byte.
pub fn renderMetrics(self: *const Service, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("# TYPE lns_station_connections_rejected_total counter\n");
    for (self.closures.items) |entry| switch (entry.termination) {
        .rejected => |err| try w.print("lns_station_connections_rejected_total{{reason=\"{s}\"}} {d}\n", .{ err.label(), entry.value }),
        else => {},
    };
    try w.writeAll("# TYPE lns_station_disconnects_total counter\n");
    for (self.closures.items) |entry| {
        try w.print("lns_station_disconnects_total{{reason=\"{s}\"}} {d}\n", .{ entry.termination.label(), entry.value });
    }
    const counters = [_]struct { []const u8, u62 }{
        .{ "malformed_messages_total", self.malformed_messages },
        .{ "unsupported_messages_total", self.unsupported_messages },
        .{ "uplinks_invalid_total", self.rejected_uplinks },
        .{ "outbound_queue_drops_total", self.queue_drops },
        .{ "timesync_drops_total", self.dropped_timesync },
        .{ "downlinks_sent_total", self.downlinks_sent },
    };
    for (counters) |c| try w.print("# TYPE lns_station_{s} counter\nlns_station_{s} {d}\n", .{ c[0], c[0], c[1] });
    try w.writeAll("# TYPE lns_station_confirmations_total counter\n");
    const results = [_]struct { []const u8, u62 }{
        .{ "confirmed", self.confirmed },
        .{ "unknown", self.confirmations.unknown },
        .{ "duplicate", self.confirmations.duplicate },
        .{ "expired", self.confirmations.expired },
        .{ "cross_gateway", self.confirmations.cross_gateway },
    };
    for (results) |r| try w.print("lns_station_confirmations_total{{result=\"{s}\"}} {d}\n", .{ r[0], r[1] });
}

// --------------------------------------------------------------- transport

const StreamTransport = struct {
    stream: uv.Tcp,
    gpa: Allocator,
    conn: ?*Connection = null,

    fn transport(self: *StreamTransport) Transport {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: Transport.VTable = .{
        .read_start = readStart,
        .read_stop = readStop,
        .write = write,
        .unflushed = unflushed,
        .shutdown = shutdown,
        .peer_certificate = peerCertificate,
        .close = close,
    };

    fn of(ctx: *anyopaque) *StreamTransport {
        return @ptrCast(@alignCast(ctx));
    }

    fn release(self: *StreamTransport) void {
        self.stream.close(struct {
            fn closed(tcp: uv.Tcp) void {
                const t = tcp.getData(StreamTransport).?;
                t.gpa.destroy(t);
            }
        }.closed);
    }

    fn readStart(ctx: *anyopaque, conn: *Connection) void {
        const self = of(ctx);
        self.conn = conn;
        self.stream.onDrain(onDrain);
        self.stream.readStart(onRead) catch conn.received(&.{}, uv.eproto);
    }

    fn onRead(tcp: *uv.Tcp, status: i64, data: []const u8) void {
        const self = tcp.getData(StreamTransport).?;
        if (self.conn) |conn| conn.received(data, status);
    }

    fn onDrain(tcp: uv.Tcp) void {
        const self = tcp.getData(StreamTransport).?;
        if (self.conn) |conn| conn.drained();
    }

    fn readStop(ctx: *anyopaque) void {
        of(ctx).stream.readStop();
    }

    fn write(ctx: *anyopaque, data: []const u8) bool {
        of(ctx).stream.write(data) catch return false;
        return true;
    }

    fn unflushed(ctx: *anyopaque) usize {
        return of(ctx).stream.unflushed();
    }

    fn shutdown(ctx: *anyopaque, conn: *Connection) void {
        const self = of(ctx);
        self.stream.shutdown(onShutdown) catch conn.shutdownDone(-1);
    }

    fn onShutdown(tcp: uv.Tcp, status: c_int) void {
        const self = tcp.getData(StreamTransport).?;
        if (self.conn) |conn| conn.shutdownDone(status);
    }

    fn peerCertificate(ctx: *anyopaque, buffer: []u8) ?[]const u8 {
        return of(ctx).stream.peerCertificateDer(buffer) catch null;
    }

    fn close(ctx: *anyopaque, conn: *Connection) void {
        const self = of(ctx);
        _ = conn;
        self.stream.close(struct {
            fn closed(tcp: uv.Tcp) void {
                const t = tcp.getData(StreamTransport).?;
                const c = t.conn;
                t.gpa.destroy(t);
                if (c) |owner| owner.transportClosed();
            }
        }.closed);
    }
};

// -------------------------------------------------------------- connection

pub const Connection = struct {
    service: *Service,
    transport: Transport,
    serial: u64,
    state: State = .http,
    input: std.ArrayList(u8) = .empty,
    eof: bool = false,
    /// Per-message decode arena (reset before each message).
    arena: std.heap.ArenaAllocator,
    timer: core.Clock.Timer,
    timer_armed: bool = false,
    writer_task: core.Task,
    /// The identity after authentication (`identity`).
    identity: ?u64 = null,
    router: u64 = 0,
    discovery: bool = false,
    router_config: []u8 = &.{},
    data_rates: []Bs.DataRate = &.{},
    installed: bool = false,
    close_sent: bool = false,
    closing: bool = false,
    termination: ?Termination = null,
    /// Termination decided; waiting for the write side to end.
    shutting_down: bool = false,
    shutdown_after: Termination = .closed,
    transport_closing: bool = false,
    waiting_drain_to_close: bool = false,
    items: std.ArrayList(Item) = .empty,
    pending: Policy.Pending(*PendingEntry),
    history: std.ArrayList(struct { diid: i64, reason: Retired }) = .empty,
    submission: ?*Submission = null,
    /// A message whose processing waits for its submission.
    held: ?Bs.Incoming = null,
    processing: bool = false,
    admission_pending: bool = false,
    confirmation_pending: bool = false,
    transport_closed: bool = false,
    accept_key: [24]u8 = undefined,

    const State = enum { http, admission, discovery, discovery_await_close, await_version, active, done };

    fn create(service: *Service, transport: Transport) !*Connection {
        const gpa = service.gpa;
        const conn = try gpa.create(Connection);
        errdefer gpa.destroy(conn);
        var pending = try Policy.Pending(*PendingEntry).empty(gpa, @intCast(service.config.pending_capacity));
        errdefer pending.deinit(gpa);
        // Full size now, so that `remember` never needs memory.
        var history: @FieldType(Connection, "history") = try .initCapacity(gpa, service.config.pending_capacity);
        errdefer history.deinit(gpa);
        conn.* = .{
            .service = service,
            .transport = transport,
            .serial = service.next_serial,
            .arena = .init(gpa),
            .timer = .{ .task = .{ .run = onTimeout } },
            .writer_task = .{ .run = onWriterTask },
            .pending = pending,
            .history = history,
        };
        service.next_serial += 1;
        return conn;
    }

    /// After `complete` (or before `start`): pending and items are empty.
    fn destroy(self: *Connection) void {
        const gpa = self.service.gpa;
        self.pending.deinit(gpa);
        self.items.deinit(gpa);
        self.history.deinit(gpa);
        self.input.deinit(gpa);
        self.arena.deinit();
        gpa.free(self.router_config);
        gpa.free(self.data_rates);
        gpa.destroy(self);
    }

    fn unref(self: *Connection, entry: *PendingEntry) void {
        entry.refs -= 1;
        if (entry.refs == 0) self.service.gpa.destroy(entry);
    }

    fn start(self: *Connection) void {
        self.armTimeout();
        self.transport.vtable.read_start(self.transport.context, self);
    }

    fn armTimeout(self: *Connection) void {
        self.service.clock.sleep(&self.timer, self.service.timeout_ns);
        self.timer_armed = true;
    }

    fn disarmTimeout(self: *Connection) void {
        if (!self.timer_armed) return;
        self.timer_armed = false;
        self.service.clock.cancel(&self.timer);
    }

    fn onTimeout(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Connection = @fieldParentPtr("timer", timer);
        self.timer_armed = false;
        if (self.shutting_down) {
            self.shutting_down = false;
            self.complete(.{ .rejected = .handshake_timeout });
        } else if (self.waiting_drain_to_close) {
            self.closeTransport();
        } else {
            self.finish(.{ .rejected = .handshake_timeout });
        }
    }

    // ------------------------------------------------------------ output

    /// The serialized raw output (`output`).
    fn output(self: *Connection, bytes: []const u8) void {
        if (self.termination != null) return;
        if (!self.transport.vtable.write(self.transport.context, bytes)) self.finish(.{ .rejected = .transport_error });
    }

    fn frame(self: *Connection, opcode: Ws.Opcode, content: []const u8) void {
        const gpa = self.service.gpa;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        Ws.appendFrame(&buf, gpa, opcode, content) catch {
            self.finish(.{ .rejected = .transport_error });
            return;
        };
        self.output(buf.items);
    }

    /// `close_output`: the first close frame only; marks the connection
    /// closing.
    fn writeClose(self: *Connection, content: []const u8) void {
        self.closing = true;
        if (self.close_sent) return;
        self.close_sent = true;
        self.frame(.close, content);
    }

    /// `write_if (fun () -> true)` for a data or control frame.
    fn write(self: *Connection, opcode: Ws.Opcode, content: []const u8) void {
        if (self.close_sent or (self.installed and self.closing)) return;
        self.frame(opcode, content);
    }

    /// `protocol_close`.
    fn protocolClose(self: *Connection, code: u16, err: Error) void {
        self.writeClose(&Ws.closePayload(code));
        self.reject(err);
    }

    fn reject(self: *Connection, err: Error) void {
        self.finish(.{ .rejected = err });
    }

    fn httpResponse(self: *Connection, status_line: []const u8, headers: []const [2][]const u8) void {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print("HTTP/1.1 {s}\r\n", .{status_line}) catch unreachable;
        for (headers) |h| w.print("{s}: {s}\r\n", .{ h[0], h[1] }) catch unreachable;
        w.writeAll("\r\n") catch unreachable;
        self.output(w.buffered());
    }

    fn httpReject(self: *Connection, status_line: []const u8, err: Error) void {
        self.httpResponse(status_line, &.{ .{ "Connection", "close" }, .{ "Content-Length", "0" } });
        self.reject(err);
    }

    // ------------------------------------------------------------- input

    pub fn received(self: *Connection, data: []const u8, status: i64) void {
        if (self.termination != null or self.shutting_down) return;
        if (status < 0) {
            if (status == uv.eof) {
                self.eof = true;
            } else {
                self.finish(.{ .rejected = .transport_error });
                return;
            }
        } else {
            self.input.appendSlice(self.service.gpa, data) catch {
                self.finish(.{ .rejected = .transport_error });
                return;
            };
        }
        self.process();
    }

    fn consume(self: *Connection, n: usize) void {
        const rest = self.input.items.len - n;
        std.mem.copyForwards(u8, self.input.items[0..rest], self.input.items[n..]);
        self.input.shrinkRetainingCapacity(rest);
    }

    fn live(self: *const Connection) bool {
        return self.termination == null and !self.shutting_down;
    }

    fn process(self: *Connection) void {
        if (self.processing) return;
        self.processing = true;
        defer self.processing = false;
        while (self.live() and self.submission == null and !self.confirmation_pending) {
            const progressed = switch (self.state) {
                .http => self.processHttp(),
                .admission => false,
                .discovery, .discovery_await_close, .await_version, .active => self.processFrame(),
                .done => false,
            };
            if (!progressed) break;
        }
    }

    fn processHttp(self: *Connection) bool {
        const window = self.input.items[0..@min(self.input.items.len, http_bytes)];
        _ = self.arena.reset(.retain_capacity);
        const parsed = Http.parse(self.arena.allocator(), window) catch {
            self.reject(.transport_error);
            return false;
        };
        switch (parsed) {
            .partial => {
                if (self.eof or window.len >= http_bytes) self.httpReject("400 Bad Request", .invalid_upgrade);
                return false;
            },
            .invalid => {
                self.httpReject("400 Bad Request", .invalid_upgrade);
                return false;
            },
            .ok => |ok| {
                self.upgrade(ok.request);
                if (!self.live()) return false;
                self.consume(ok.consumed);
                return true;
            },
        }
    }

    fn upgrade(self: *Connection, request: Http.Request) void {
        const service = self.service;
        // An upgrade request ends at the HTTP headers.
        const lengths = request.count("content-length");
        if (request.count("transfer-encoding") != 0 or lengths > 1 or
            (lengths == 1 and !std.mem.eql(u8, request.single("content-length").?, "0")))
            return self.httpReject("400 Bad Request", .invalid_upgrade);
        const upgrade_value = request.single("upgrade");
        const version = request.single("sec-websocket-version");
        const key = request.single("sec-websocket-key");
        const host = request.single("host");
        if (!std.mem.eql(u8, request.meth, "GET") or !request.http_1_1 or
            upgrade_value == null or version == null or key == null or host == null or
            !std.ascii.eqlIgnoreCase(upgrade_value.?, "websocket") or
            !std.mem.eql(u8, version.?, "13") or host.?.len == 0 or
            !request.upgradePresent() or !Http.validKey(key.?))
            return self.httpReject("400 Bad Request", .invalid_upgrade);
        const identity: ?u64 = switch (service.callbacks.authentication) {
            .bearer => blk: {
                const value = request.single("authorization") orelse break :blk null;
                if (value.len <= 7 or !std.ascii.eqlIgnoreCase(value[0..7], "bearer ")) break :blk null;
                break :blk service.callbacks.authenticate(service.callbacks.context, value[7..]);
            },
            .client_certificate => |credentials| blk: {
                var der: [16384]u8 = undefined;
                const certificate = self.transport.vtable.peer_certificate(self.transport.context, &der);
                const found = credentials.authenticate(certificate) orelse break :blk null;
                break :blk found.router();
            },
        };
        const router = identity orelse return self.httpReject("401 Unauthorized", .unauthorized);
        self.identity = router;
        self.router = router;
        if (service.base.isDiscovery(request.resource)) {
            self.discovery = true;
        } else {
            const path = service.base.endpointPath(self.arena.allocator(), router) catch return self.reject(.transport_error);
            if (!std.mem.eql(u8, request.resource, path)) return self.httpReject("403 Forbidden", .router_mismatch);
            if (service.callbacks.router_config_async) |admission| {
                self.admission_pending = true;
                self.accept_key = key.?[0..24].*;
                self.state = .admission;
                service.admission_work += 1;
                self.transport.vtable.read_stop(self.transport.context);
                admission.request(admission.context, router, .{ .context = self, .complete = onRouterAdmission });
                return;
            }
            const setup = service.callbacks.router_config(service.callbacks.context, router) orelse
                return self.httpReject("403 Forbidden", .unknown_router);
            const gpa = service.gpa;
            self.router_config = gpa.dupe(u8, setup.config.json) catch return self.reject(.transport_error);
            self.data_rates = gpa.dupe(Bs.DataRate, setup.data_rates) catch return self.reject(.transport_error);
        }
        self.httpResponse("101 Switching Protocols", &.{
            .{ "Connection", "Upgrade" },
            .{ "Upgrade", "websocket" },
            .{ "Sec-WebSocket-Accept", &Ws.acceptKey(key.?) },
        });
        self.state = if (self.discovery) .discovery else .await_version;
    }

    fn onRouterAdmission(context: *anyopaque, setup: ?RouterSetup) void {
        const self: *Connection = @ptrCast(@alignCast(context));
        const service = self.service;
        if (!self.admission_pending) return;
        self.admission_pending = false;
        service.admission_work -= 1;
        service.work_changed.broadcast();
        if (!self.live()) {
            if (self.transport_closed) self.destroy();
            return;
        }
        const admitted = setup orelse return self.httpReject("403 Forbidden", .unknown_router);
        self.router_config = service.gpa.dupe(u8, admitted.config.json) catch return self.reject(.transport_error);
        self.data_rates = service.gpa.dupe(Bs.DataRate, admitted.data_rates) catch return self.reject(.transport_error);
        self.httpResponse("101 Switching Protocols", &.{
            .{ "Connection", "Upgrade" },
            .{ "Upgrade", "websocket" },
            .{ "Sec-WebSocket-Accept", &Ws.acceptKey(&self.accept_key) },
        });
        if (!self.live()) return;
        self.state = .await_version;
        self.transport.vtable.read_start(self.transport.context, self);
        self.process();
    }

    /// One frame through `read_frame`/`read_text`; false when waiting.
    fn processFrame(self: *Connection) bool {
        const service = self.service;
        const awaiting_close = self.state == .discovery_await_close;
        const parsed = Ws.parse(self.input.items, self.eof, service.config.max_frame_bytes);
        switch (parsed) {
            .partial => return false,
            .eof => {
                if (awaiting_close) {
                    self.endDiscovery();
                } else {
                    self.finish(.peer_eof);
                }
                return false;
            },
            .failed => |failure| {
                if (failure.closeCode()) |code| self.writeClose(&Ws.closePayload(code));
                self.reject(if (awaiting_close)
                    .invalid_close
                else switch (failure) {
                    .frame_payload_too_big => .oversized_frame,
                    .close_frame_with_one_byte_payload => .invalid_close,
                    else => .invalid_frame,
                });
                return false;
            },
            .frame => |f| {
                // Copy the frame: handlers may enqueue while it is in use.
                _ = self.arena.reset(.retain_capacity);
                const content = self.arena.allocator().dupe(u8, f.frame.content) catch {
                    self.reject(.transport_error);
                    return false;
                };
                const opcode = f.frame.opcode;
                const final = f.frame.final;
                self.consume(f.consumed);
                if (awaiting_close) {
                    if (opcode == .close and Ws.validClose(content)) {
                        self.endDiscovery();
                    } else {
                        self.reject(.invalid_close);
                    }
                    return false;
                }
                self.textFrame(opcode, final, content);
                return self.live();
            },
        }
    }

    /// `read_text` for one frame; text goes on to the phase handler.
    fn textFrame(self: *Connection, opcode: Ws.Opcode, final: bool, content: []const u8) void {
        switch (opcode) {
            .text => if (final) {
                if (std.unicode.utf8ValidateSlice(content)) return self.text(content);
                logger.debug("lns.station", "invalid_utf8", "Station text frame contains invalid UTF-8", .{});
                return self.malformed();
            } else self.protocolClose(1002, .invalid_frame),
            .binary => self.protocolClose(1003, .binary_frame),
            .close => {
                if (!Ws.validClose(content)) return self.protocolClose(1002, .invalid_close);
                // Echo the close (the first close only), then end normally.
                self.closing = true;
                if (!self.close_sent) {
                    self.close_sent = true;
                    self.frame(.close, content);
                }
                self.stopClosed();
            },
            .ping => self.write(.pong, content),
            .pong => {},
            else => self.protocolClose(1002, .invalid_frame),
        }
    }

    fn malformed(self: *Connection) void {
        self.service.malformed_messages = count(self.service.malformed_messages);
        self.protocolClose(1007, .malformed_message);
    }

    fn limits(self: *const Connection) Bs.Limits {
        return .{ .max_bytes = self.service.config.max_frame_bytes, .max_depth = Bs.default_limits.max_depth };
    }

    fn sendJson(self: *Connection, message: Bs.Outgoing) void {
        const content = Bs.encodeServerMessage(self.arena.allocator(), message) catch return self.reject(.transport_error);
        if (content.len > self.service.config.max_frame_bytes) return self.protocolClose(1009, .oversized_frame);
        self.write(.text, content);
    }

    fn text(self: *Connection, content: []const u8) void {
        switch (self.state) {
            .discovery => self.discoveryRequest(content),
            .await_version, .active => self.receive(content),
            else => unreachable,
        }
    }

    fn discoveryRequest(self: *Connection, content: []const u8) void {
        const service = self.service;
        const request = switch (Bs.decodeRouterInfoRequest(self.arena.allocator(), self.limits(), content) catch return self.reject(.transport_error)) {
            .ok => |r| r,
            .err => return self.malformed(),
        };
        const router = self.router;
        var endpoint_text: []const u8 = "";
        const reply: Bs.RouterInfoResponse, const termination: Termination = if (request.router != router)
            .{ .{ .router_error = .{ .router = request.router, .@"error" = "Router identity mismatch" } }, .{ .rejected = .router_mismatch } }
        else if (service.callbacks.router_config(service.callbacks.context, router) == null)
            .{ .{ .router_error = .{ .router = router, .@"error" = "Unknown router" } }, .{ .rejected = .unknown_router } }
        else blk: {
            endpoint_text = service.base.endpoint(self.arena.allocator(), router) catch return self.reject(.transport_error);
            break :blk .{ .{ .router_endpoint = .{ .router = router, .muxs = service.config.mux, .uri = endpoint_text } }, .closed };
        };
        self.sendJson(.{ .router_info = reply });
        if (!self.live()) return;
        self.writeClose(&Ws.closePayload(1000));
        if (!self.live()) return;
        self.shutdown_after = termination;
        self.state = .discovery_await_close;
    }

    /// The peer answered the discovery close (or ended the stream).
    fn endDiscovery(self: *Connection) void {
        self.beginShutdown(self.shutdown_after, false);
    }

    /// `receive`.
    fn receive(self: *Connection, content: []const u8) void {
        const service = self.service;
        const phase: Policy.Phase = if (self.state == .active) .active else .await_version;
        const message = switch (Bs.decodeGatewayMessage(self.arena.allocator(), self.limits(), content) catch return self.reject(.transport_error)) {
            .ok => |m| m,
            .err => |e| {
                switch (e) {
                    .invalid_value => |v| if (std.mem.eql(u8, v.field, "protocol")) {
                        service.unsupported_messages = count(service.unsupported_messages);
                        return self.protocolClose(1002, .unsupported_version);
                    },
                    .unknown_msgtype => {
                        logDecodeError(phase, e);
                        service.unsupported_messages = count(service.unsupported_messages);
                        return self.malformed();
                    },
                    else => {},
                }
                logDecodeError(phase, e);
                return self.malformed();
            },
        };
        switch (Policy.receive(phase, message)) {
            .configure, .deliver => {},
            .unexpected_message => {
                service.unsupported_messages = count(service.unsupported_messages);
                return self.protocolClose(1002, .unexpected_message);
            },
            .unsupported_version => {
                service.unsupported_messages = count(service.unsupported_messages);
                return self.protocolClose(1002, .unsupported_version);
            },
        }
        if (phase == .await_version) return self.configure();
        self.deliver(message);
    }

    fn configure(self: *Connection) void {
        const service = self.service;
        self.sendJson(.{ .router_config = .{ .json = self.router_config } });
        if (!self.live()) return;
        self.disarmTimeout();
        if (service.stopped) return self.finish(.cancelled);
        service.active_connections += 1;
        const previous = service.active.install(service.gpa, self.router, self) catch {
            service.active_connections -= 1;
            return self.reject(.transport_error);
        };
        self.installed = true;
        self.state = .active;
        const prior_open = if (previous) |old| !old.closing else false;
        if (!prior_open) if (service.on_transmit_ready) |ready| ready(service.callbacks.context, self.router);
        if (previous) |old| {
            old.closing = true;
            old.finish(.replaced);
        }
    }

    fn deliver(self: *Connection, message: Bs.Incoming) void {
        const service = self.service;
        if (self.closing) return;
        switch (message) {
            .dntxed => |tx| self.confirm(tx),
            .updf, .jreq => if (!service.stopped) {
                const result = G.Station.toUplink(self.arena.allocator(), 50_000, self.router, self.data_rates, message) catch return self.reject(.transport_error);
                switch (result) {
                    .ok => |uplink| {
                        const submission = self.arena.allocator().create(Submission) catch return self.reject(.transport_error);
                        submission.* = .{ .uplink = uplink, .conn = self };
                        self.submission = submission;
                        self.held = message;
                        service.ingress_work += 1;
                        service.received_uplinks = count(service.received_uplinks);
                        service.callbacks.submit_uplink(service.callbacks.context, submission);
                        if (self.submission != null and !submission.completed) {
                            self.transport.vtable.read_stop(self.transport.context);
                        }
                        return;
                    },
                    .err => service.rejected_uplinks = count(service.rejected_uplinks),
                }
            },
            .timesync_request => |request| if (!service.stopped) self.timesync(request.txtime),
            .propdf => service.unsupported_messages = count(service.unsupported_messages),
            .version => unreachable,
        }
        if (!self.live()) return;
        service.callbacks.on_message(service.callbacks.context, self.router, message);
    }

    /// The submission finished (`Fun.protect`'s `finally`).
    fn submitted(self: *Connection) void {
        const service = self.service;
        const message = self.held.?;
        self.held = null;
        self.submission = null;
        service.ingress_work -= 1;
        service.work_changed.broadcast();
        if (!self.live()) return;
        service.callbacks.on_message(service.callbacks.context, self.router, message);
        if (!self.live()) return;
        // Resumed from the submitter's stack: continue outside the reader.
        if (self.processing) return;
        self.transport.vtable.read_start(self.transport.context, self);
        self.process();
    }

    fn timesync(self: *Connection, txtime: i64) void {
        const service = self.service;
        // Unix time of 1980-01-06 00:00:00 UTC, the start of GPS time.
        const gps_us = (service.wall_now() - 315_964_800.0 + @as(f64, @floatFromInt(service.utc_gps_offset_s))) * 1_000_000.0;
        const sent = if (gps_us >= 0 and gps_us < 0x1p63) switch (Bs.timesyncResponse(txtime, @intFromFloat(gps_us))) {
            .ok => |message| blk: {
                self.enqueue(.{}, .{ .timesync = message }) catch break :blk false;
                break :blk true;
            },
            .err => false,
        } else false;
        if (!sent) service.dropped_timesync = count(service.dropped_timesync);
    }

    fn remember(self: *Connection, diid: i64, reason: Retired) void {
        if (self.history.items.len >= self.service.config.pending_capacity) _ = self.history.orderedRemove(0);
        self.history.appendAssumeCapacity(.{ .diid = diid, .reason = reason });
    }

    fn expire(self: *Connection, now: i64) void {
        self.pending.filter(.{ self, now }, struct {
            fn keep(ctx: struct { *Connection, i64 }, diid: i64, entry: *PendingEntry) bool {
                if (ctx[1] < entry.expires) return true;
                ctx[0].remember(diid, .expired);
                ctx[0].unref(entry);
                return false;
            }
        }.keep);
    }

    fn enqueue(self: *Connection, options: Sender.Options, message: root.Outbound) (Allocator.Error || root.SendError)!void {
        const service = self.service;
        const gpa = service.gpa;
        const now = service.monoMs();
        if (self.closing) return error.Offline;
        if (reached(now, options.handoff_deadline_mono_ms) or reached(now, options.expires_mono_ms)) return error.TooLate;
        if (self.items.items.len >= service.config.outbound_capacity) {
            service.queue_drops = count(service.queue_drops);
            return error.QueueFull;
        }
        const outgoing: Bs.Outgoing = switch (message) {
            .downlink => |d| .{ .dnmsg = d.message },
            .timesync => |t| .{ .timesync_response = t },
        };
        var entry: ?*PendingEntry = null;
        switch (message) {
            .downlink => |d| {
                const e = try gpa.create(PendingEntry);
                e.* = .{
                    .diid = d.diid,
                    .handoff_deadline = options.handoff_deadline_mono_ms,
                    .expires = options.expires_mono_ms orelse now + 10_000,
                    .on_confirm = options.on_confirm,
                };
                errdefer gpa.destroy(e);
                self.expire(now);
                self.pending.add(d.diid, e) catch |err| switch (err) {
                    error.Full => {
                        service.queue_drops = count(service.queue_drops);
                        return error.PendingFull;
                    },
                    error.Duplicate => return error.DuplicateDiid,
                };
                entry = e;
            },
            .timesync => {},
        }
        errdefer if (entry) |e| {
            _ = self.pending.take(e.diid);
            gpa.destroy(e);
        };
        // (on error the entry was never queued: both references go)
        const content = try Bs.encodeServerMessage(gpa, outgoing);
        if (content.len > service.config.max_frame_bytes) {
            gpa.free(content);
            return error.OutboundTooLarge;
        }
        errdefer gpa.free(content);
        try self.items.append(gpa, .{ .entry = entry, .content = content });
        service.outbound_work += 1;
        service.queue.post(&self.writer_task);
    }

    fn onConfirmationDone(context: *anyopaque) void {
        const self: *Connection = @ptrCast(@alignCast(context));
        std.debug.assert(self.confirmation_pending);
        self.confirmation_pending = false;
        self.service.ingress_work -= 1;
        self.service.work_changed.broadcast();
        if (!self.live()) {
            if (self.transport_closed and !self.admission_pending) self.destroy();
            return;
        }
        if (self.processing) return;
        self.transport.vtable.read_start(self.transport.context, self);
        self.process();
    }

    fn confirm(self: *Connection, tx: Bs.Dntxed) void {
        const service = self.service;
        self.expire(service.monoMs());
        if (self.pending.find(tx.diid)) |entry| {
            if (!entry.writing) {
                service.confirmations.unknown = count(service.confirmations.unknown);
                return;
            }
            _ = self.pending.take(tx.diid);
            self.remember(tx.diid, .duplicate);
            service.confirmed = count(service.confirmed);
            const on_confirm = entry.on_confirm;
            self.unref(entry);
            if (service.callbacks.on_confirmed_async) |callback| {
                self.confirmation_pending = true;
                service.ingress_work += 1;
                callback(service.callbacks.context, self.router, tx.diid, .{ .confirmed = tx }, .{ .context = self, .run = onConfirmationDone });
                if (self.confirmation_pending and self.live()) self.transport.vtable.read_stop(self.transport.context);
            } else service.callbacks.on_outcome(service.callbacks.context, self.router, tx.diid, .{ .confirmed = tx });
            if (on_confirm) |c| c.run(c.context);
            return;
        }
        var reason: ?Retired = null;
        for (self.history.items) |h| if (h.diid == tx.diid) {
            reason = h.reason;
        };
        const counts = &service.confirmations;
        if (reason) |r| switch (r) {
            .duplicate => counts.duplicate = count(counts.duplicate),
            .expired => counts.expired = count(counts.expired),
        } else {
            const now = service.monoMs();
            const cross = service.active.exists(.{ self.router, tx.diid, now }, struct {
                fn pred(ctx: struct { u64, i64, i64 }, gateway: u64, other: *Connection) bool {
                    if (gateway == ctx[0]) return false;
                    const entry = other.pending.find(ctx[1]) orelse return false;
                    return ctx[2] < entry.expires;
                }
            }.pred);
            if (cross) counts.cross_gateway = count(counts.cross_gateway) else counts.unknown = count(counts.unknown);
        }
    }

    // ------------------------------------------------------------ writer

    pub fn drained(self: *Connection) void {
        if (self.waiting_drain_to_close) {
            self.closeTransport();
            return;
        }
        if (self.items.items.len > 0) self.service.queue.post(&self.writer_task);
    }

    fn onWriterTask(task: *core.Task) void {
        const self: *Connection = @fieldParentPtr("writer_task", task);
        self.writeQueued();
    }

    /// `write_queued`: one item per drained transport.
    fn writeQueued(self: *Connection) void {
        const service = self.service;
        while (self.live() and !self.closing and self.items.items.len > 0) {
            if (self.transport.vtable.unflushed(self.transport.context) > 0) return;
            const item = self.items.orderedRemove(0);
            defer {
                service.gpa.free(item.content);
                if (item.entry) |e| self.unref(e);
            }
            var written = false;
            if (!self.close_sent and !self.closing and self.startWrite(item.entry)) {
                self.frame(.text, item.content);
                written = self.live();
                if (written and item.entry != null) service.downlinks_sent = count(service.downlinks_sent);
            }
            if (!written) service.dropOutbound(1);
            service.finishOutbound(1);
        }
    }

    fn startWrite(self: *Connection, entry: ?*PendingEntry) bool {
        const e = entry orelse return true;
        const now = self.service.monoMs();
        const current = self.pending.find(e.diid) orelse return false;
        if (current != e) return false;
        if (reached(now, e.expires) or reached(now, e.handoff_deadline)) {
            _ = self.pending.take(e.diid);
            self.remember(e.diid, .expired);
            self.unref(e);
            return false;
        }
        e.writing = true;
        return true;
    }

    // --------------------------------------------------------- shutdown

    /// A normal end that sends the write-side shutdown first.
    fn stopClosed(self: *Connection) void {
        if (self.installed) {
            self.beginShutdown(.closed, true);
        } else {
            // The version exchange ended: OCaml ends without a shutdown.
            self.finish(.closed);
        }
    }

    fn beginShutdown(self: *Connection, termination: Termination, fresh_timeout: bool) void {
        if (!self.live()) return;
        if (!self.close_sent and !fresh_timeout) return self.finish(termination);
        self.closing = true;
        self.shutting_down = true;
        self.shutdown_after = termination;
        self.transport.vtable.read_stop(self.transport.context);
        if (fresh_timeout) {
            self.disarmTimeout();
            self.armTimeout();
        }
        self.transport.vtable.shutdown(self.transport.context, self);
    }

    pub fn shutdownDone(self: *Connection, status: c_int) void {
        _ = status;
        if (!self.shutting_down) return;
        self.shutting_down = false;
        self.complete(self.shutdown_after);
    }

    /// `termination_of` raised: end without a shutdown.
    fn finish(self: *Connection, termination: Termination) void {
        if (self.termination != null) return;
        if (self.shutting_down) self.shutting_down = false;
        self.complete(termination);
    }

    /// `handle`'s `cleanup`, then the flow's close.
    fn complete(self: *Connection, termination: Termination) void {
        if (self.termination != null) return;
        const service = self.service;
        const gpa = service.gpa;
        self.termination = termination;
        self.state = .done;
        self.closing = true;
        self.disarmTimeout();
        service.queue.withdraw(&self.writer_task);
        if (self.submission) |submission| {
            self.submission = null;
            self.held = null;
            service.ingress_work -= 1;
            service.work_changed.broadcast();
            submission.cancel.cancel();
        }
        service.removeConnection(self);
        if (self.installed) {
            service.active.removeCurrent(self.router, self, struct {
                fn eq(a: *Connection, b: *Connection) bool {
                    return a == b;
                }
            }.eq);
            for (self.pending.ids(), self.pending.items()) |diid, entry| {
                _ = entry;
                service.callbacks.on_outcome(service.callbacks.context, self.router, diid, .{ .failed = termination });
            }
            service.active_connections -= 1;
        }
        self.pending.filter(self, struct {
            fn none(conn: *Connection, _: i64, entry: *PendingEntry) bool {
                conn.unref(entry);
                return false;
            }
        }.none);
        const unwritten = self.items.items.len;
        if (unwritten > 0) {
            service.dropOutbound(unwritten);
            service.finishOutbound(unwritten);
        }
        for (self.items.items) |item| {
            gpa.free(item.content);
            if (item.entry) |e| self.unref(e);
        }
        self.items.clearRetainingCapacity();
        self.history.clearRetainingCapacity();
        service.recordClose(self.identity, termination);
        self.transport.vtable.read_stop(self.transport.context);
        // Let written bytes (a close frame, an HTTP rejection) reach the
        // kernel before closing, as Eio's completed writes did; bounded by
        // the handshake timeout.
        // Cancellation abandons blocked writes, as Eio's does.
        if (termination != .cancelled and self.transport.vtable.unflushed(self.transport.context) > 0) {
            self.waiting_drain_to_close = true;
            self.armTimeout();
        } else {
            self.closeTransport();
        }
    }

    fn closeTransport(self: *Connection) void {
        if (self.transport_closing) return;
        self.transport_closing = true;
        self.waiting_drain_to_close = false;
        self.disarmTimeout();
        self.transport.vtable.close(self.transport.context, self);
    }

    pub fn transportClosed(self: *Connection) void {
        self.transport_closed = true;
        if (!self.admission_pending and !self.confirmation_pending) self.destroy();
    }
};

fn reached(now: i64, deadline: ?i64) bool {
    const d = deadline orelse return false;
    return now >= d;
}

/// Field paths come from the schema. Never log the unknown message type,
/// invalid value, or text of the incoming frame.
fn logDecodeError(phase: Policy.Phase, err: Bs.DecodeError) void {
    const reason: []const u8, const field: []const u8 = switch (err) {
        .missing_field => |f| .{ "missing field", f },
        .wrong_type => |w| .{ "wrong type", w.field },
        .invalid_value => |v| .{ "invalid value", v.field },
        .bad_hex => |f| .{ "invalid hex", f },
        .unknown_msgtype => .{ "unknown message type", "msgtype" },
        .invalid_json => .{ "invalid JSON", "$" },
        .too_large => .{ "message too large", "$" },
        .too_deep => .{ "excessive nesting", "$" },
        .invalid_phy_payload => .{ "invalid radio payload", "$" },
    };
    logger.debug("lns.station", "decode_error", "Station message rejected", .{
        .phase = if (phase == .await_version) "version exchange" else "data",
        .reason = reason,
        .field = field,
    });
}

// PORT STATUS
// source: lib/basic_station_server/basic_station_server.ml (`create`, `run`,
//   `handle`, `upgrade`, `discovery`, `receive`, `serve_data`, `enqueue`,
//   `confirm`, `timesync`, `sender`/`send_via`/`send`, counts,
//   `render_metrics`)
// status: complete
// divergences: callbacks take a context pointer; `submit_uplink` completes
//   a `Submission` (reading pauses until then; cancelled when the
//   connection ends); `on_confirm` is a `Confirm`; `run` is the listener's
//   accept callback and `cancel` ends it; `await_ingress`/`await_outbound`
//   wait on `work_changed` while `ingressWork`/`outboundWork` are non-zero;
//   a `Sender` names its connection by serial (no GC); renegotiation and
//   early data cannot be enabled, so `validate` has no TLS case; writes
//   never block, so a written downlink counts as sent once handed to the
//   transport; the close waits (bounded by the handshake timeout) for
//   written bytes to reach the kernel.

// Port of test/basic_station_server/service_test.ml.
//
// The scenarios run the service on a libuv loop with a mock clock and a
// raw-socket client (station_tls_fixture.zig); each waits at most five real seconds.
const testing = std.testing;
const GatewayCore = @import("lorawan").gateway_core;
const ClassBDispatch = @import("../runtime/class_b_dispatch.zig");
const StationTxOutcome = @import("../runtime/station_tx_outcome.zig");
const Domain = @import("../domain.zig");
const Store = @import("../store.zig");
const P = root.Policy;
const H = @import("test/station_tls_fixture.zig");
const timesync_message = "{\"msgtype\":\"timesync\",\"txtime\":17}";
const radio = "\"Freq\":868100000,\"upinfo\":{\"rctx\":2,\"xtime\":9223372036854775807,\"gpstime\":123000001,\"rssi\":-73,\"snr\":-1.25}";
const jreq = "{\"msgtype\":\"jreq\",\"MHdr\":4,\"JoinEui\":\"00-0F-A1-23-00-F8-01-00\",\"DevEui\":\"ff-01-02-03-04-05-06-07\",\"DevNonce\":4660,\"MIC\":-1,\"DR\":7," ++ radio ++ "}";
const propdf = "{\"msgtype\":\"propdf\",\"FRMPayload\":\"e0ab01020304\",\"DR\":5," ++ radio ++ "}";

const ReservationProbe = struct {
    calls: usize = 0,
    gateway: ?Domain.Eui64 = null,
    tenant: ?Domain.TenantId = null,
    downlink_id: ?i64 = null,

    fn release(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.gateway = gateway;
        self.tenant = tenant;
        self.downlink_id = downlink_id;
    }
};

fn versionMessage(arena: std.mem.Allocator, protocol: i64) !Bs.Incoming {
    const text = try std.fmt.allocPrint(arena, "{{\"msgtype\":\"version\",\"station\":\"fixture\",\"firmware\":\"\",\"package\":\"\",\"model\":\"\",\"protocol\":{d},\"features\":\"\"}}", .{protocol});
    return switch (try Bs.decodeGatewayMessage(arena, Bs.default_limits, text)) {
        .ok => |m| m,
        .err => error.TestUnexpectedResult,
    };
}

fn eqlString(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "service policy" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = switch (try Bs.decodeGatewayMessage(arena, Bs.default_limits, timesync_message)) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(P.Decision.configure, P.receive(.await_version, try versionMessage(arena, 2)));
    const unsupported: Bs.Incoming = .{ .version = .{ .station = "fixture", .firmware = "", .package = "", .model = "", .features = "", .protocol = 1 } };
    try testing.expectEqual(P.Decision.unsupported_version, P.receive(.await_version, unsupported));
    try testing.expectEqual(P.Decision.unexpected_message, P.receive(.await_version, t));
    try testing.expectEqual(P.Decision.unexpected_message, P.receive(.active, try versionMessage(arena, 2)));
    try testing.expectEqual(P.Decision.deliver, P.receive(.active, t));

    const router: u64 = 1;
    var routes: P.Routes([]const u8) = .empty;
    defer routes.deinit(testing.allocator);
    try testing.expectEqual(@as(?[]const u8, null), try routes.install(testing.allocator, router, "old"));
    try testing.expectEqualStrings("old", (try routes.install(testing.allocator, router, "new")).?);
    routes.removeCurrent(router, "old", eqlString);
    try testing.expectEqualStrings("new", routes.find(router).?);
    routes.removeCurrent(router, "new", eqlString);
    try testing.expectEqual(@as(?[]const u8, null), routes.find(router));

    var pending = try P.Pending([]const u8).empty(testing.allocator, 1);
    defer pending.deinit(testing.allocator);
    try pending.add(1, "first");
    try testing.expectError(error.Duplicate, pending.add(1, "other"));
    try testing.expectError(error.Full, pending.add(2, "other"));
    try testing.expectEqual(@as(?[]const u8, null), pending.take(2));
    try testing.expectEqualStrings("first", pending.take(1).?);
    try testing.expectEqual(@as(?[]const u8, null), pending.take(1));
    try pending.add(2, "other");
    try testing.expectError(error.InvalidArgument, P.Pending(u8).empty(testing.allocator, 0));
}

test "service pending order" {
    // OCaml `Map` iterates in signed key order; the sorted store keeps it.
    var pending = try P.Pending(u8).empty(testing.allocator, 4);
    defer pending.deinit(testing.allocator);
    for ([_]i64{ 5, -3, 9, 0 }, 0..) |id, i| try pending.add(id, @intCast(i));
    try testing.expectEqualSlices(i64, &.{ -3, 0, 5, 9 }, pending.ids());
    try testing.expectEqual(@as(?u8, 0), pending.take(5));
    pending.filter({}, struct {
        fn keep(_: void, id: i64, _: u8) bool {
            return id != 0;
        }
    }.keep);
    try testing.expectEqualSlices(i64, &.{ -3, 9 }, pending.ids());
}

// ---------------------------------------------------------------- scenarios

fn downlink(diid: i64) !root.Outbound {
    const message = switch (try Bs.dnmsg(testing.allocator, 1, diid, 0, .{ .class_a = .{
        .rx_delay = 1,
        .windows = .{ .rx1 = .{ .dr = 0, .freq = 868100000 } },
        .xtime = 1,
        .rctx = 0,
    } }, "a")) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    return .{ .downlink = .{ .diid = diid, .message = message } };
}

/// `Server.send server ~router (downlink diid)`, freeing the message.
fn sendDownlink(service: *Service, diid: i64) !void {
    const out = try downlink(diid);
    defer out.downlink.message.deinit(testing.allocator);
    return service.send(H.router, out);
}

fn sendVia(router_sender: Service.Sender, options: Service.Sender.Options, diid: i64) !void {
    const out = try downlink(diid);
    defer out.downlink.message.deinit(testing.allocator);
    return router_sender.send(options, out);
}

fn txConfirmation(buffer: []u8, diid: i64) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"msgtype\":\"dntxed\",\"diid\":{d},\"DevEui\":\"00-00-00-00-00-00-00-01\",\"rctx\":0,\"xtime\":1,\"txtime\":1,\"gpstime\":0}}", .{diid}) catch unreachable;
}

fn rejected(err: root.Error) root.Termination {
    return .{ .rejected = err };
}

test "service WSS and discovery" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .tls = true });
    defer f.deinit();
    const Case = struct { token: []const u8, payload: []const u8, expected: []const u8, reason: root.Termination };
    const cases = [_]Case{
        .{ .token = "test-router", .payload = "{\"router\":\"::1\"}", .expected = "{\"router\":\"0:0:0:1\",\"muxs\":\"0:0:0:2\",\"uri\":\"wss://station.test/lns/gateway/0000000000000001\"}", .reason = .closed },
        .{ .token = "test-router", .payload = "{\"router\":\"::3\"}", .expected = "{\"router\":\"0:0:0:3\",\"error\":\"Router identity mismatch\"}", .reason = rejected(.router_mismatch) },
        .{ .token = "unknown", .payload = "{\"router\":\"::3\"}", .expected = "{\"router\":\"0:0:0:3\",\"error\":\"Unknown router\"}", .reason = rejected(.unknown_router) },
    };
    for (cases) |case| {
        const client = try f.connect(H.discovery_path, case.token);
        defer client.close();
        try testing.expectEqual(@as(u16, 101), client.status);
        try client.sendText(case.payload);
        const actual = try client.recvText();
        const a = try std.json.parseFromSlice(std.json.Value, testing.allocator, actual, .{});
        defer a.deinit();
        const e = try std.json.parseFromSlice(std.json.Value, testing.allocator, case.expected, .{});
        defer e.deinit();
        try testing.expect(jsonEql(a.value, e.value));
        try client.recvClose(1000);
        try client.sendClose(1000);
        try client.expectEof();
        const close = try f.recorder.event(&f.loop);
        try testing.expect(close.termination.eql(case.reason));
    }
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
    {
        const client = try f.connect(H.discovery_path, "test-router");
        defer client.close();
        try client.sendText("{\"router\":1}");
        _ = try client.recvText();
        try client.recvClose(1000);
        try client.sendText("unexpected after server close");
        try client.expectEof();
    }
    try f.recorder.expectEvent(&f.loop, H.router, rejected(.invalid_close));
}

fn jsonEql(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .object => |ao| {
            if (b != .object or ao.count() != b.object.count()) return false;
            var it = ao.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse return false;
                if (!jsonEql(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
        .array => |aa| {
            if (b != .array or aa.items.len != b.array.items.len) return false;
            for (aa.items, b.array.items) |x, y| if (!jsonEql(x, y)) return false;
            return true;
        },
        .string => |s| return b == .string and std.mem.eql(u8, s, b.string),
        .integer => |i| return b == .integer and i == b.integer,
        .number_string => |s| return b == .number_string and std.mem.eql(u8, s, b.number_string),
        else => return std.meta.eql(a, b),
    }
}

test "service upgrade and frame rejection" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{});
    defer f.deinit();
    const port = f.service.listeningPort();
    var buf: [512]u8 = undefined;
    const TestHttp = struct {
        fn run(fx: *H.Fixture, p: u16, req: []const u8, status: u16, reason: root.Error) !void {
            const client = try H.Client.connect(testing.allocator, &fx.loop, p, null, req);
            defer client.close();
            try testing.expectEqual(status, client.status);
            const close = try fx.recorder.event(&fx.loop);
            try testing.expect(close.termination.eql(rejected(reason)));
        }
    };
    try TestHttp.run(&f, port, H.request(&buf, H.data_path, "bad", "13"), 401, .unauthorized);
    try TestHttp.run(&f, port, H.request(&buf, "/lns/gateway/0000000000000003", "test-router", "13"), 403, .router_mismatch);
    try TestHttp.run(&f, port, H.request(&buf, H.data_path, "test-router", "12"), 400, .invalid_upgrade);
    {
        const long = try testing.allocator.alloc(u8, 5 + 8192);
        defer testing.allocator.free(long);
        @memcpy(long[0..5], "GET /");
        @memset(long[5..], 'a');
        try TestHttp.run(&f, port, long, 400, .invalid_upgrade);
    }
    const WithHeaders = struct {
        fn make(out: *std.ArrayList(u8), headers: []const u8) ![]const u8 {
            var b: [512]u8 = undefined;
            const upgrade = H.request(&b, H.data_path, "test-router", "13");
            out.clearRetainingCapacity();
            try out.appendSlice(testing.allocator, upgrade[0 .. upgrade.len - 2]);
            try out.appendSlice(testing.allocator, headers);
            try out.appendSlice(testing.allocator, "\r\n");
            return out.items;
        }
    };
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(testing.allocator);
    {
        var headers: std.ArrayList(u8) = .empty;
        defer headers.deinit(testing.allocator);
        const a60: [60]u8 = @splat('a');
        for (0..140) |i| try headers.print(testing.allocator, "X-Station-{d}: {s}\r\n", .{ i, &a60 });
        try TestHttp.run(&f, port, try WithHeaders.make(&scratch, headers.items), 400, .invalid_upgrade);
    }
    try TestHttp.run(&f, port, try WithHeaders.make(&scratch, "Content-Length: 1\r\n"), 400, .invalid_upgrade);
    try TestHttp.run(&f, port, try WithHeaders.make(&scratch, "Transfer-Encoding: chunked\r\n"), 400, .invalid_upgrade);

    const TestWs = struct {
        fn run(fx: *H.Fixture, active: bool, comptime send_fn: fn (*H.Client) anyerror!void, code: u16, reason: root.Error) !void {
            const client = try fx.connect(H.data_path, "test-router");
            defer client.close();
            try testing.expectEqual(@as(u16, 101), client.status);
            if (active) try H.enableConfig(client, fx.router_config.json);
            try send_fn(client);
            try client.recvClose(code);
            try fx.recorder.expectEvent(&fx.loop, H.router, rejected(reason));
        }
    };
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendText(timesync_message);
        }
    }.s, 1002, .unexpected_message);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            var b: [256]u8 = undefined;
            try c.sendText(H.version(&b, 1));
        }
    }.s, 1002, .unsupported_version);
    try TestWs.run(&f, true, struct {
        fn s(c: *H.Client) !void {
            var b: [256]u8 = undefined;
            try c.sendText(H.version(&b, 2));
        }
    }.s, 1002, .unexpected_message);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendText("{");
        }
    }.s, 1007, .malformed_message);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(2, true, "x");
        }
    }.s, 1003, .binary_frame);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.raw("\x81\xfe\x04\x01");
        }
    }.s, 1009, .oversized_frame);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendClose(1005);
        }
    }.s, 1002, .invalid_close);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(8, true, "x");
        }
    }.s, 1002, .invalid_close);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(8, true, "\x03\xe8\xff");
        }
    }.s, 1002, .invalid_close);
    try TestWs.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(1, false, "x");
        }
    }.s, 1002, .invalid_frame);
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
    {
        const client = try f.connect(H.data_path, "test-router");
        try H.enableConfig(client, f.router_config.json);
        client.close();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .peer_eof);
}

test "service connection and handshake limits" {
    var f: H.Fixture = undefined;
    var cfg = H.config(.loopback_plaintext);
    cfg.max_connections = 1;
    try f.init(testing.allocator, .{ .config = cfg });
    defer f.deinit();
    {
        const first = try f.connect(H.data_path, "test-router");
        defer first.close();
        try testing.expectEqual(@as(u16, 101), first.status);
        const extra = try H.Client.open(testing.allocator, &f.loop, f.service.listeningPort(), null);
        try f.recorder.expectEvent(&f.loop, null, rejected(.connection_limit));
        extra.close();
        f.loop.advance();
        try f.recorder.expectEvent(&f.loop, H.router, rejected(.handshake_timeout));
    }
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
}

fn expectOutcome(f: *H.Fixture, diid: i64, outcome: root.Outcome) !void {
    const event = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(H.router, event.router);
    try testing.expectEqual(diid, event.diid);
    try testing.expect(std.meta.activeTag(outcome) == std.meta.activeTag(event.outcome));
    if (outcome == .failed) try testing.expect(outcome.failed.eql(event.outcome.failed));
}

test "service replacement and outbound bounds" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .tls = true, .transmit_ready = true });
    defer f.deinit();
    const s = &f.service;
    var buf: [256]u8 = undefined;
    try testing.expectError(error.Offline, sendDownlink(s, 1));
    {
        const old = try f.connect(H.data_path, "test-router");
        defer old.close();
        try H.enableConfig(old, f.router_config.json);
        try testing.expectEqual(@as(usize, 1), f.recorder.transmit_ready);
        try sendDownlink(s, 1);
        try testing.expectError(error.DuplicateDiid, sendDownlink(s, 1));
        try sendDownlink(s, 2);
        try testing.expectError(error.QueueFull, sendDownlink(s, 3));
        _ = try old.recvText();
        _ = try old.recvText();
        try sendDownlink(s, 3);
        _ = try old.recvText();
        try testing.expectError(error.PendingFull, sendDownlink(s, 4));
        try old.sendText(txConfirmation(&buf, 1));
        {
            const event = try f.recorder.nextOutcome(&f.loop);
            try testing.expectEqual(@as(i64, 1), event.diid);
            try testing.expect(event.outcome == .confirmed);
            try testing.expectEqual(H.router, event.router);
        }
        try sendDownlink(s, 4);
        {
            const invalid = try f.connect(H.data_path, "test-router");
            defer invalid.close();
            try invalid.sendText(H.version(&buf, 1));
            try invalid.recvClose(1002);
        }
        try f.recorder.expectEvent(&f.loop, H.router, rejected(.unsupported_version));
        try testing.expectEqual(@as(usize, 1), f.recorder.transmit_ready);
        _ = try old.recvText();
        {
            const replacement = try f.connect(H.data_path, "test-router");
            defer replacement.close();
            try H.enableConfig(replacement, f.router_config.json);
            try testing.expectEqual(@as(usize, 1), f.recorder.transmit_ready);
            for ([_]i64{ 2, 3, 4 }) |diid| try expectOutcome(&f, diid, .{ .failed = .replaced });
            try f.recorder.expectEvent(&f.loop, H.router, .replaced);
            try old.expectEof();
            try sendDownlink(s, 2);
            _ = try replacement.recvText();
            try replacement.closeNormally();
            try expectOutcome(&f, 2, .{ .failed = .closed });
            try f.recorder.expectEvent(&f.loop, H.router, .closed);
        }
        try testing.expectError(error.Offline, sendDownlink(s, 2));
    }
    {
        const reconnected = try f.connect(H.data_path, "test-router");
        defer reconnected.close();
        try H.enableConfig(reconnected, f.router_config.json);
        try testing.expectEqual(@as(usize, 2), f.recorder.transmit_ready);
    }
}

test "service downlink confirmations and deadlines" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{});
    defer f.deinit();
    f.recorder.confirmations_auth = true;
    f.recorder.any_router = true;
    var buf: [256]u8 = undefined;
    const first = try f.connect(H.data_path, "test-router");
    defer first.close();
    try H.enableConfig(first, f.router_config.json);
    const router_sender = f.service.sender(H.router).?;
    const confirm = f.recorder.confirmHook();
    try sendVia(router_sender, .{ .handoff_deadline_mono_ms = 10, .expires_mono_ms = 1000, .on_confirm = confirm }, 1);
    f.loop.setMs(10);
    try H.barrier(first, "barrier");
    try testing.expectError(error.TooLate, sendVia(router_sender, .{ .handoff_deadline_mono_ms = 10, .expires_mono_ms = 1000, .on_confirm = confirm }, 2));
    try first.sendText(txConfirmation(&buf, 1));
    try H.barrier(first, "barrier");
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().expired);
    try sendVia(router_sender, .{ .expires_mono_ms = 1000, .on_confirm = confirm }, 2);
    _ = try first.recvText();
    {
        const second = try f.connect("/lns/gateway/0000000000000002", "second");
        defer second.close();
        try H.enableConfig(second, f.router_config.json);
        try second.sendText(txConfirmation(&buf, 2));
        try H.barrier(second, "barrier");
        try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().cross_gateway);
        try testing.expectEqual(@as(usize, 0), f.recorder.confirmed);
        try second.closeNormally();
    }
    _ = try f.recorder.event(&f.loop);
    try first.sendText(txConfirmation(&buf, 2));
    try first.sendText(txConfirmation(&buf, 2));
    try first.sendText(txConfirmation(&buf, 99));
    try H.barrier(first, "barrier");
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().duplicate);
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().unknown);
    try sendVia(router_sender, .{ .expires_mono_ms = 30, .on_confirm = confirm }, 3);
    _ = try first.recvText();
    f.loop.setMs(30);
    try first.sendText(txConfirmation(&buf, 3));
    try H.barrier(first, "barrier");
    try testing.expectEqual(@as(u62, 2), f.service.confirmationCounts().expired);
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
    try sendVia(router_sender, .{ .expires_mono_ms = 1000, .on_confirm = confirm }, 4);
    _ = try first.recvText();
    try first.closeNormally();
    _ = try f.recorder.event(&f.loop);
    try testing.expectError(error.Offline, sendVia(router_sender, .{ .expires_mono_ms = 1000, .on_confirm = confirm }, 5));
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
}

/// The Eio_mock flow of `blocked_writer`: input is the upgrade and the
/// version; the first write after the upgrade never completes.
const BlockedTransport = struct {
    conn: ?*Service.Connection = null,
    writes: usize = 0,
    blocked: bool = false,
    closed: bool = false,

    const vtable: Service.Transport.VTable = .{
        .read_start = readStart,
        .read_stop = noop,
        .write = write,
        .unflushed = unflushed,
        .shutdown = shutdown,
        .peer_certificate = peer,
        .close = close,
    };

    fn of(ctx: *anyopaque) *BlockedTransport {
        return @ptrCast(@alignCast(ctx));
    }

    fn readStart(ctx: *anyopaque, conn: *Service.Connection) void {
        const self = of(ctx);
        if (self.conn != null) return;
        self.conn = conn;
        var buf: [512]u8 = undefined;
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(testing.allocator);
        input.appendSlice(testing.allocator, H.request(&buf, H.data_path, "test-router", "13")) catch unreachable;
        var vbuf: [256]u8 = undefined;
        H.appendClientFrame(testing.allocator, &input, 1, true, H.version(&vbuf, 2)) catch unreachable;
        conn.received(input.items, @intCast(input.items.len));
    }

    fn noop(_: *anyopaque) void {}

    fn write(ctx: *anyopaque, data: []const u8) bool {
        const self = of(ctx);
        _ = data;
        self.writes += 1;
        // The 101 response and router_config pass; the writer's first
        // frame blocks.
        if (self.writes > 2) self.blocked = true;
        return true;
    }

    fn unflushed(ctx: *anyopaque) usize {
        return if (of(ctx).blocked) 1 else 0;
    }

    fn shutdown(_: *anyopaque, conn: *Service.Connection) void {
        conn.shutdownDone(0);
    }

    fn peer(_: *anyopaque, _: []u8) ?[]const u8 {
        return null;
    }

    fn close(ctx: *anyopaque, conn: *Service.Connection) void {
        of(ctx).closed = true;
        conn.transportClosed();
    }
};

test "service blocked WebSocket writer" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    const rc = try H.routerConfigFixture(testing.allocator);
    defer rc.deinit(testing.allocator);
    var recorder: H.Recorder = .{ .gpa = testing.allocator, .setup = .{ .config = rc, .data_rates = &H.unavailable_rates } };
    defer recorder.deinit();
    var service: Service = undefined;
    try service.init(testing.allocator, null, H.config(.loopback_plaintext), recorder.callbacks(), .{
        .queue = &loop.runtime.queue,
        .clock = loop.mock.clock(),
        .wall_now = H.wallNow,
    });
    var transport: BlockedTransport = .{};
    try testing.expect(service.adopt(.{ .context = &transport, .vtable = &BlockedTransport.vtable }));
    const router_sender = service.sender(H.router).?;
    try sendVia(router_sender, .{}, 1);
    try H.waitUntil(&loop, &transport, struct {
        fn started(t: *BlockedTransport) bool {
            return t.blocked;
        }
    }.started);
    try sendVia(router_sender, .{}, 2);
    try sendVia(router_sender, .{}, 3);
    try testing.expectError(error.QueueFull, sendVia(router_sender, .{}, 4));
    service.cancel();
    try testing.expect(transport.closed);
    loop.pump();
    service.deinit();
}

fn enqueueOnTimesync(recorder: *H.Recorder, router: u64) void {
    const out = downlink(33) catch unreachable;
    defer out.downlink.message.deinit(testing.allocator);
    recorder.service.?.send(router, out) catch @panic("enqueue while processing input");
}

test "service queued close" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .tls = true });
    defer f.deinit();
    f.recorder.on_timesync = enqueueOnTimesync;
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, f.router_config.json);
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(testing.allocator);
    try H.appendClientFrame(testing.allocator, &frames, 1, true, timesync_message);
    try H.appendClientFrame(testing.allocator, &frames, 8, true, &std.mem.toBytes(std.mem.nativeToBig(u16, 1000)));
    try client.raw(frames.items);
    try client.recvClose(1000);
    try expectOutcome(&f, 33, .{ .failed = .closed });
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
}

fn cancelOnTimesync(recorder: *H.Recorder, _: u64) void {
    recorder.service.?.cancel();
}

test "service cancellation" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{});
    defer f.deinit();
    f.recorder.on_timesync = cancelOnTimesync;
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, f.router_config.json);
    try sendDownlink(&f.service, 22);
    try client.sendText(timesync_message);
    try expectOutcome(&f, 22, .{ .failed = .cancelled });
    try f.recorder.expectEvent(&f.loop, H.router, .cancelled);
    try testing.expectError(error.Offline, sendDownlink(&f.service, 22));
}

fn updf(buffer: []u8, dr: u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"msgtype\":\"updf\",\"MHdr\":64,\"DevAddr\":-2147483647,\"FCtrl\":129,\"FCnt\":65535,\"FOpts\":\"02\",\"FPort\":42,\"FRMPayload\":\"aBcD\",\"MIC\":-2147483648,\"DR\":{d},{s}}}", .{ dr, radio }) catch unreachable;
}

fn ingressConfig() !root.RouterConfig.Built {
    return root.RouterConfig.build(testing.allocator, "EU868", "000013");
}

test "service Class B beacon configuration and downlink" {
    const enabled = try root.RouterConfig.buildWithBeacon(testing.allocator, true, "EU868", "000013");
    defer enabled.deinit(testing.allocator);
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, enabled.config.json);
    const router_sender = f.service.sender(H.router).?;
    const class_b_downlink: GatewayCore.Downlink = .{
        .gateway = H.router,
        .phy_payload = "\x01\x02",
        .frequency_hz = 869_525_000,
        .data_rate = .{ .lora = .{ .spreading_factor = 9, .bandwidth_hz = 125_000 } },
        .timing = .{ .gps = 1_384_035_213_125_000 },
    };
    const message = switch (try ClassBDispatch.stationMessage(testing.allocator, router_sender, .{ .bits = H.router }, 73, class_b_downlink)) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    defer message.deinit(testing.allocator);
    try router_sender.send(.{}, .{ .downlink = .{ .diid = 73, .message = message } });
    const json = try std.json.parseFromSlice(std.json.Value, testing.allocator, try client.recvText(), .{});
    defer json.deinit();
    try testing.expectEqual(@as(i64, 73), json.value.object.get("diid").?.integer);
    try testing.expectEqual(@as(i64, 1), json.value.object.get("dC").?.integer);
    try testing.expectEqual(@as(i64, 1_384_035_213_125_000), json.value.object.get("gpstime").?.integer);
    try testing.expectEqual(@as(i64, 3), json.value.object.get("DR").?.integer);
    try testing.expectEqual(@as(i64, 869_525_000), json.value.object.get("Freq").?.integer);

    var confirm_buffer: [256]u8 = undefined;
    try client.sendText(txConfirmation(&confirm_buffer, 73));
    const confirmed = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(H.router, confirmed.router);
    try testing.expectEqual(@as(i64, 73), confirmed.diid);
    try testing.expect(confirmed.outcome == .confirmed);
    var reservation_probe: ReservationProbe = .{};
    const tenant = try Domain.TenantId.ofString("alpha");
    const confirmed_attempt: Store.DownlinkTx.GatewayAttempt = .{ .tenant = tenant, .downlink_id = 73 };
    StationTxOutcome.complete(.accepted, confirmed_attempt, .{ .bits = H.router }, .{ .context = &reservation_probe, .call = ReservationProbe.release });
    try testing.expectEqual(@as(usize, 0), reservation_probe.calls);

    const failed_message = switch (try ClassBDispatch.stationMessage(testing.allocator, router_sender, .{ .bits = H.router }, 74, class_b_downlink)) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    defer failed_message.deinit(testing.allocator);
    try router_sender.send(.{}, .{ .downlink = .{ .diid = 74, .message = failed_message } });
    _ = try client.recvText();
    try client.closeNormally();
    const failed = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(H.router, failed.router);
    try testing.expectEqual(@as(i64, 74), failed.diid);
    try testing.expect(failed.outcome == .failed);
    const failed_attempt: Store.DownlinkTx.GatewayAttempt = .{ .tenant = tenant, .downlink_id = 74 };
    StationTxOutcome.complete(.{ .rejected = .{ .unknown = "STATION_FAILED" } }, failed_attempt, .{ .bits = H.router }, .{ .context = &reservation_probe, .call = ReservationProbe.release });
    try testing.expectEqual(@as(usize, 1), reservation_probe.calls);
    try testing.expect(reservation_probe.gateway.?.eql(.{ .bits = H.router }));
    try testing.expect(reservation_probe.tenant.?.eql(tenant));
    try testing.expectEqual(@as(i64, 74), reservation_probe.downlink_id.?);
}

test "service Class C immediate downlink and confirmation" {
    const enabled = try ingressConfig();
    defer enabled.deinit(testing.allocator);
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, enabled.config.json);
    const router_sender = f.service.sender(H.router).?;
    try testing.expectEqual(@as(usize, 16), router_sender.dataRates().len);
    // `Lns_cli.Downlink_dispatch.to_station` of an Immediate RX2 downlink
    // (EU868 RX2: DR0, 869.525 MHz) with rctx 17; that module is ported
    // with lorawan_cli, so the Station timing is given directly.
    const message = switch (try Bs.dnmsg(testing.allocator, H.router, 74, 0, .{ .class_c = .{
        .rx2 = .{ .dr = 0, .freq = 869_525_000 },
        .rctx = 17,
    } }, "\x01\x02")) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    defer message.deinit(testing.allocator);
    try router_sender.send(.{ .on_confirm = f.recorder.confirmHook() }, .{ .downlink = .{ .diid = 74, .message = message } });
    try testing.expectEqualStrings(
        "{\"msgtype\":\"dnmsg\",\"DevEui\":\"00-00-00-00-00-00-00-01\",\"diid\":74,\"pdu\":\"0102\",\"priority\":0,\"dC\":2,\"RX2DR\":0,\"RX2Freq\":869525000,\"rctx\":17}",
        try client.recvText(),
    );
    var buf: [256]u8 = undefined;
    try client.sendText(txConfirmation(&buf, 74));
    try client.sendText(txConfirmation(&buf, 74));
    try H.barrier(client, "confirmed");
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().duplicate);
    try client.closeNormally();
}

fn expectUplink(actual: @import("lorawan").gateway_core.Uplink, data_rate: @import("lorawan").gateway_core.DataRate, payload: []const u8) !void {
    try testing.expectEqual(H.router, actual.gateway);
    try testing.expectEqualSlices(u8, payload, actual.phy_payload);
    try testing.expectEqual(@as(i64, 868_100_000), actual.frequency_hz);
    try testing.expectEqual(data_rate, actual.data_rate);
    try testing.expectEqual(@as(?f64, -73), actual.rssi_dbm);
    try testing.expectEqual(@as(?f64, -1.25), actual.snr_db);
    try testing.expectEqual(std.math.maxInt(i64), actual.counter.?.xtime.xtime);
    try testing.expectEqual(@as(i64, 2), actual.counter.?.xtime.rctx);
    try testing.expectEqual(@as(?i64, 123_000_001), actual.gps_time_us);
}

test "service uplink normalization and timesync" {
    const enabled = try ingressConfig();
    defer enabled.deinit(testing.allocator);
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .utc_gps_offset_s = 13, .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    var buf: [512]u8 = undefined;
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, enabled.config.json);
        try client.sendText(updf(&buf, 5));
        try expectUplink(try f.recorder.nextSubmission(&f.loop), .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125_000 } }, "\x40\x01\x00\x00\x80\x81\xff\xff\x02\x2a\xab\xcd\x00\x00\x00\x80");
        try client.sendText(jreq);
        try expectUplink(try f.recorder.nextSubmission(&f.loop), .{ .fsk = .{ .bitrate = 50_000 } }, "\x04\x00\x01\xf8\x00\x23\xa1\x0f\x00\x07\x06\x05\x04\x03\x02\x01\xff\x34\x12\xff\xff\xff\xff");
        try client.sendText(propdf);
        try client.sendText(updf(&buf, 15));
        try client.sendText(timesync_message);
        try testing.expectEqualStrings("{\"msgtype\":\"timesync\",\"txtime\":17,\"gpstime\":1384035213125000}", try client.recvText());
        try client.sendText("{\"msgtype\":\"future_station_message\"}");
        try client.recvClose(1007);
    }
    try f.recorder.expectEvent(&f.loop, H.router, rejected(.malformed_message));
    try testing.expectEqual(@as(usize, 2), f.recorder.submitted);
    try testing.expectEqual(root.IngressCounts{ .unsupported_messages = 2, .rejected_uplinks = 1, .dropped_timesync = 0 }, f.service.ingressCounts());
}

test "service ingress saturation and cancellation" {
    const enabled = try ingressConfig();
    defer enabled.deinit(testing.allocator);
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    f.recorder.submit_mode = .isolated;
    f.recorder.any_router = true;
    var buf: [512]u8 = undefined;
    const first = try f.connect(H.data_path, "test-router");
    defer first.close();
    try H.enableConfig(first, enabled.config.json);
    try first.sendText(updf(&buf, 5));
    try first.sendText(updf(&buf, 5));
    try H.waitUntil(&f.loop, &f.recorder, struct {
        fn entered(r: *H.Recorder) bool {
            return r.blocked != null;
        }
    }.entered);
    {
        const other = try f.connect("/lns/gateway/0000000000000003", "unknown");
        defer other.close();
        try H.enableConfig(other, enabled.config.json);
        try other.sendText(updf(&buf, 5));
        try other.sendText(timesync_message);
        _ = try other.recvText();
        // The single-slot stream holds router 1's first uplink; router 3's
        // submission waits behind it without blocking router 3's reader.
        try testing.expectEqual(H.router, (try f.recorder.nextSubmission(&f.loop)).gateway);
        try testing.expectEqual(@as(u64, 3), (try f.recorder.nextSubmission(&f.loop)).gateway);
        try other.sendText(updf(&buf, 5));
        try testing.expectEqual(@as(u64, 3), (try f.recorder.nextSubmission(&f.loop)).gateway);
        {
            const replacement = try f.connect(H.data_path, "test-router");
            defer replacement.close();
            try H.enableConfig(replacement, enabled.config.json);
        }
        try H.waitUntil(&f.loop, &f.recorder, struct {
            fn cancelled(r: *H.Recorder) bool {
                return r.blocked_cancelled;
            }
        }.cancelled);
        try other.sendText(timesync_message);
        _ = try other.recvText();
    }
}

test "service graceful drain" {
    const enabled = try ingressConfig();
    defer enabled.deinit(testing.allocator);
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    f.recorder.submit_mode = .block;
    var buf: [512]u8 = undefined;
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, enabled.config.json);
    try client.sendText(updf(&buf, 5));
    try H.waitUntil(&f.loop, &f.recorder, struct {
        fn entered(r: *H.Recorder) bool {
            return r.blocked != null;
        }
    }.entered);
    f.service.stopAccepting();
    try testing.expectEqual(@as(usize, 1), f.service.ingressWork());
    f.recorder.release();
    try H.waitUntil(&f.loop, &f.service, struct {
        fn idle(s: *Service) bool {
            return s.ingressWork() == 0;
        }
    }.idle);
    try sendDownlink(&f.service, 51);
    try H.waitUntil(&f.loop, &f.service, struct {
        fn idle(s: *Service) bool {
            return s.outboundWork() == 0;
        }
    }.idle);
    const reply = try std.json.parseFromSlice(std.json.Value, testing.allocator, try client.recvText(), .{});
    defer reply.deinit();
    try testing.expectEqual(@as(i64, 51), reply.value.object.get("diid").?.integer);
    try client.sendText(updf(&buf, 5));
    try client.sendText(txConfirmation(&buf, 51));
    const event = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(@as(i64, 51), event.diid);
    try testing.expect(event.outcome == .confirmed);
    try testing.expectEqual(@as(usize, 1), f.recorder.submitted);
}

test "service configuration validation" {
    const base = H.config(.loopback_plaintext);
    var bad: [7]Service.Config = @splat(base);
    bad[0].bind_address = "0.0.0.0";
    bad[1].public_wss_base = "ws://station.test";
    bad[2].max_frame_bytes = 0;
    bad[3].max_connections = 0;
    bad[4].outbound_capacity = 0;
    bad[5].pending_capacity = 0;
    bad[6].handshake_timeout_s = std.math.nan(f64);
    for (bad) |cfg| try testing.expectError(error.InvalidArgument, Service.validate(cfg));
    try Service.validate(base);
}

test "service metrics" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{});
    defer f.deinit();
    {
        const client = try f.connect(H.data_path, "bad");
        defer client.close();
    }
    _ = try f.recorder.event(&f.loop);
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    _ = try f.recorder.event(&f.loop);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try f.service.renderMetrics(&out.writer);
    try testing.expectEqualStrings(
        \\# TYPE lns_station_connections_rejected_total counter
        \\lns_station_connections_rejected_total{reason="unauthorized"} 1
        \\# TYPE lns_station_disconnects_total counter
        \\lns_station_disconnects_total{reason="closed"} 1
        \\lns_station_disconnects_total{reason="unauthorized"} 1
        \\# TYPE lns_station_malformed_messages_total counter
        \\lns_station_malformed_messages_total 0
        \\# TYPE lns_station_unsupported_messages_total counter
        \\lns_station_unsupported_messages_total 0
        \\# TYPE lns_station_uplinks_invalid_total counter
        \\lns_station_uplinks_invalid_total 0
        \\# TYPE lns_station_outbound_queue_drops_total counter
        \\lns_station_outbound_queue_drops_total 0
        \\# TYPE lns_station_timesync_drops_total counter
        \\lns_station_timesync_drops_total 0
        \\# TYPE lns_station_downlinks_sent_total counter
        \\lns_station_downlinks_sent_total 0
        \\# TYPE lns_station_confirmations_total counter
        \\lns_station_confirmations_total{result="confirmed"} 0
        \\lns_station_confirmations_total{result="unknown"} 0
        \\lns_station_confirmations_total{result="duplicate"} 0
        \\lns_station_confirmations_total{result="expired"} 0
        \\lns_station_confirmations_total{result="cross_gateway"} 0
        \\
    , out.written());
}

test "a close is counted in place and its reason moves to the front" {
    var f: H.Fixture = undefined;
    try f.init(testing.allocator, .{});
    defer f.deinit();
    const unauthorized: Termination = .{ .rejected = .unauthorized };
    f.service.recordClose(null, .closed);
    f.service.recordClose(null, unauthorized);
    f.service.recordClose(null, .closed);

    const items = f.service.closures.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expect(items[0].termination.eql(.closed));
    try testing.expectEqual(@as(u62, 2), items[0].value);
    try testing.expect(items[1].termination.eql(unauthorized));
    try testing.expectEqual(@as(u62, 1), items[1].value);
}
