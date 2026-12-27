//! libuv UDP listener for GWMP (Semtech UDP) gateways.
//!
//! Port of lib/lorawan/udp_listener.ml. A thin adapter around
//! `udp_session.Session`: it owns the datagram socket handle, runs the
//! receive loop, sends the session's replies and hands uplinks to consumers
//! through a bounded `async_core.Stream`. It contains no LoRaWAN MAC logic.
//!
//! Concurrency: every function runs on the libuv loop thread. The receive
//! callback handles a datagram to completion (acknowledgement included)
//! before the loop can run anything else, which is the Zig form of OCaml's
//! `Eio.Cancel.protect` around handling: `stop` never strands a datagram
//! that was already read.
//!
//! Logging uses the `lorawan.udp` scope. Gateway EUIs, packet types and
//! sizes are logged at debug level; raw payloads at debug level only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Result = @import("../../result.zig").Result;
const core = @import("../../async/async_core.zig");
const udp = @import("../../udp.zig");
const uv = @import("../../uv.zig");
const logger = @import("../../logger.zig");
const Gwmp = @import("gwmp.zig");
const Json = @import("gwmp_json.zig");
const S = @import("udp_session.zig");
const GatewayEui = Gwmp.GatewayEui;

pub const log_source = "lorawan.udp";

pub const Config = struct {
    /// Receive buffer size; longer datagrams are truncated. At most
    /// `Gwmp.max_datagram_bytes`.
    recv_buffer_bytes: u32 = Gwmp.max_datagram_bytes,
    /// Uplink queue depth.
    queue_capacity: u32 = 1024,
    /// How long a gateway's PULL_DATA address stays valid for downlinks.
    gateway_timeout_s: f64 = 30,
    /// Gateway table bound; see `Session.create`.
    max_gateways: u32 = 4096,
    /// Gateways to serve; null accepts every gateway. The first datagram
    /// rejected from each EUI is logged at warning level, repeats at debug
    /// level only.
    allowlist: ?[]const GatewayEui = null,
};

/// `recv_buffer_bytes = 65535`, `queue_capacity = 1024`,
/// `gateway_timeout_s = 30`, `max_gateways = 4096`, no allowlist.
pub const default_config: Config = .{};

fn validate(config: Config) error{InvalidArgument}!void {
    if (config.recv_buffer_bytes == 0 or config.recv_buffer_bytes > Gwmp.max_datagram_bytes) return error.InvalidArgument;
    if (config.queue_capacity == 0) return error.InvalidArgument;
    if (!(config.gateway_timeout_s > 0)) return error.InvalidArgument;
    if (config.max_gateways == 0) return error.InvalidArgument;
}

fn gatewayTimeoutNs(config: Config) i64 {
    const ns = config.gateway_timeout_s * 1e9;
    if (ns >= 9.2e18) return std.math.maxInt(i64);
    return @max(1, @as(i64, @intFromFloat(ns)));
}

/// The empty session that `create` and `ofSocket` build from `config`: same
/// allowlist, gateway timeout (rounded down to nanoseconds, at least 1) and
/// table bound. Use it to `restore` a gateway table before `ofSocket`.
pub fn newSession(gpa: Allocator, config: Config) error{ InvalidArgument, OutOfMemory }!S.Session {
    try validate(config);
    return S.Session.create(gpa, .{ .allowlist = config.allowlist, .gateway_timeout_ns = gatewayTimeoutNs(config), .max_gateways = config.max_gateways });
}

/// An uplink in the queue; its JSON is an owned copy (free with `deinit`).
pub const QueuedUplink = struct {
    uplink: S.Uplink,

    pub fn deinit(self: QueuedUplink, gpa: Allocator) void {
        switch (self.uplink) {
            inline else => |u| gpa.free(u.json),
        }
    }

    pub fn gateway(self: QueuedUplink) GatewayEui {
        return switch (self.uplink) {
            inline else => |u| u.gateway,
        };
    }
};

pub const Error = union(enum) {
    /// No fresh PULL_DATA address, or an invalid payload.
    downlink: S.DownlinkError,
    /// The send failed (static reason).
    send_failed: []const u8,

    /// `error_to_string`.
    pub fn format(self: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .downlink => |e| try e.format(w),
            .send_failed => |e| try w.print("send failed: {s}", .{e}),
        }
    }
};

/// Called when a PULL_DATA changes a gateway's downlink path from unknown or
/// stale to fresh; repeated PULL_DATA while the path remains fresh does not
/// call it again. Runs synchronously in the receive callback.
pub const TransmitReady = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (?*anyopaque, GatewayEui) void,
};

/// Called for every packet accepted from a gateway, keepalives included.
/// Runs synchronously in the receive callback.
pub const PacketObserver = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (?*anyopaque, S.Observed) void,
};

pub const Options = struct {
    /// Task queue for the uplink stream's waiters.
    queue: *core.RunQueue,
    /// Monotonic clock: timestamps for the session.
    clock: core.Clock,
    on_transmit_ready: ?TransmitReady = null,
    on_packet: ?PacketObserver = null,
};

pub const Listener = struct {
    gpa: Allocator,
    socket: udp.Socket,
    clock: core.Clock,
    buffer: []u8,
    queue_capacity: u32,
    uplinks: core.Stream(QueuedUplink),
    on_transmit_ready: ?TransmitReady,
    on_packet: ?PacketObserver,
    session: S.Session,
    running: bool = false,

    fn make(gpa: Allocator, loop: uv.Loop, config: Config, o: Options, session: S.Session) !*Listener {
        const self = try gpa.create(Listener);
        errdefer gpa.destroy(self);
        const buffer = try gpa.alloc(u8, config.recv_buffer_bytes);
        errdefer gpa.free(buffer);
        var uplinks = try core.Stream(QueuedUplink).init(gpa, o.queue, config.queue_capacity);
        errdefer uplinks.deinit(gpa);
        const socket = try udp.Socket.create(gpa, loop);
        self.* = .{ .gpa = gpa, .socket = socket, .clock = o.clock, .buffer = buffer, .queue_capacity = config.queue_capacity, .uplinks = uplinks, .on_transmit_ready = o.on_transmit_ready, .on_packet = o.on_packet, .session = session };
        socket.setData(self);
        return self;
    }

    /// Binds a UDP socket to `address` (IPv4 or IPv6, with its port).
    /// Nothing is received until `run`.
    ///
    /// `error.InvalidArgument` if a numeric `config` field is not positive or
    /// `recv_buffer_bytes` exceeds `Gwmp.max_datagram_bytes`;
    /// `error.AddressInUse`/`error.BindFailed` if the socket cannot be bound.
    pub fn create(gpa: Allocator, loop: uv.Loop, config: Config, o: Options, address: S.Address) !*Listener {
        var session = try newSession(gpa, config);
        errdefer session.deinit();
        const self = try make(gpa, loop, config, o, session);
        var storage: posix.sockaddr.storage = undefined;
        self.socket.bindAddress(toSockaddr(address, &storage)) catch |e| {
            self.release(false); // the errdefer frees the session
            return e;
        };
        var text: [64]u8 = undefined;
        logger.info(log_source, "udp_bound", std.fmt.bufPrint(&text, "bound {f}", .{address}) catch "bound", .{});
        return self;
    }

    /// Serves GWMP on an existing, already bound datagram socket, for
    /// example one inherited through systemd socket activation. `config` is
    /// validated as for `create`; `recv_buffer_bytes` sizes the receive
    /// buffer, it does not change the socket's kernel buffer.
    ///
    /// - `session` (default `newSession(config)`) is the initial gateway
    ///   state, for example one restored from a snapshot; the listener takes
    ///   it over. Its gateway timeout, table bound and allowlist must equal
    ///   those `newSession` derives from `config`.
    /// - The listener never closes `fd`: it serves a `dup` of it. Several
    ///   listeners may use the same socket or dups of it; each datagram is
    ///   then delivered to exactly one of the listeners that are running.
    ///
    /// `error.InvalidArgument` if `config` is invalid or `session` does not
    /// match it. `session` is taken over only on success: after any error
    /// the caller still owns it.
    pub fn ofSocket(gpa: Allocator, loop: uv.Loop, config: Config, o: Options, session: ?S.Session, fd: posix.socket_t) !*Listener {
        var fresh = try newSession(gpa, config);
        var initial = fresh;
        if (session) |s| {
            defer fresh.deinit();
            if (!sessionMatches(s, &fresh)) return error.InvalidArgument;
            initial = s;
        }
        // Frees the session only if this call created it.
        errdefer if (session == null) initial.deinit();
        const copy = std.c.dup(fd);
        if (copy < 0) return error.Unexpected;
        errdefer _ = std.c.close(copy);
        const self = try make(gpa, loop, config, o, initial);
        self.socket.open(copy) catch |e| {
            self.release(false);
            return e;
        };
        return self;
    }

    fn sessionMatches(s: S.Session, fresh: *const S.Session) bool {
        if (s.gateway_timeout_ns != fresh.gateway_timeout_ns or s.max_gateways != fresh.max_gateways) return false;
        const a = s.allowlist orelse return fresh.allowlist == null;
        const b = fresh.allowlist orelse return false;
        if (a.count() != b.count()) return false;
        var it = a.keyIterator();
        while (it.next()) |k| if (!b.contains(k.*)) return false;
        return true;
    }

    /// Stops receiving and closes the handle (the inherited `fd` of
    /// `ofSocket` stays open). Queued uplinks are freed; no stream waiter may
    /// be parked.
    pub fn destroy(self: *Listener) void {
        self.release(true);
    }

    fn release(self: *Listener, free_session: bool) void {
        self.stop();
        self.socket.close();
        while (self.uplinks.tryTake()) |u| u.deinit(self.gpa);
        self.uplinks.deinit(self.gpa);
        if (free_session) self.session.deinit();
        self.gpa.free(self.buffer);
        self.gpa.destroy(self);
    }

    /// Receives datagrams until `stop`: acknowledges PUSH_DATA and
    /// PULL_DATA, records gateway addresses and adds uplinks to `uplinks`.
    /// When the queue is full the uplink is dropped and counted; the
    /// acknowledgement is still sent, and receiving never waits on the
    /// queue. Malformed datagrams are counted and logged at debug level.
    /// Failures to send a reply are logged and do not stop receiving.
    pub fn run(self: *Listener) !void {
        if (self.running) return;
        try self.socket.recvStart(allocate, receive);
        self.running = true;
    }

    /// OCaml's cancellation of `run`: stops receiving without closing the
    /// socket, so another listener can then `run` on it. Datagrams not yet
    /// received stay in the kernel queue for the next reader.
    pub fn stop(self: *Listener) void {
        if (!self.running) return;
        self.socket.recvStop();
        self.running = false;
    }

    /// The bound local port (for `create` on port 0).
    pub fn localPort(self: *const Listener) !u16 {
        const fd = try self.socket.state.handle.fileno();
        var storage: posix.sockaddr.storage = undefined;
        var len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        if (std.c.getsockname(fd, @ptrCast(&storage), &len) != 0) return error.Unexpected;
        return (fromSockaddr(@ptrCast(&storage)) orelse return error.Unexpected).port;
    }

    pub fn counters(self: *const Listener) S.Counters {
        return self.session.counters;
    }

    fn now(self: *const Listener) S.Time {
        return @intCast(self.clock.now());
    }

    fn allocate(socket: *udp.Socket, _: usize) ?[]u8 {
        const self = socket.getData(Listener) orelse return null;
        return self.buffer;
    }

    fn receive(socket: *udp.Socket, nread: isize, _: []u8, address: ?*const uv.SocketAddress, _: c_uint) void {
        const self = socket.getData(Listener) orelse return;
        if (nread < 0) {
            logger.warn(log_source, "udp_recv_failed", "receive failed", .{ .code = nread });
            return;
        }
        // nread == 0 with no address: nothing more to read now.
        const raw = address orelse return;
        const source = fromSockaddr(raw) orelse {
            logger.debug(log_source, "udp_ignored", "ignored datagram: invalid source", .{});
            return;
        };
        self.handleDatagram(source, self.buffer[0..@intCast(nread)]);
    }

    fn handleDatagram(self: *Listener, source: S.Address, datagram: []const u8) void {
        const now_ns = self.now();
        const before = self.session.counters;
        // Readiness needs the path state before this PULL_DATA.
        const newly_ready: ?GatewayEui = if (self.on_transmit_ready != null) switch (Gwmp.decode(datagram)) {
            .ok => |p| if (p == .pull_data and self.session.gatewayAddress(now_ns, p.pull_data.gateway) == null) p.pull_data.gateway else null,
            .err => null,
        } else null;
        const step = self.session.handle(now_ns, source, datagram);
        const after = self.session.counters;
        if (newly_ready) |g| if (after.pull_data > before.pull_data and after.gateway_table_full == before.gateway_table_full)
            self.on_transmit_ready.?.call(self.on_transmit_ready.?.ctx, g);
        if (step.observed) |observed| if (self.on_packet) |observer| observer.call(observer.ctx, observed);

        var from_buf: [64]u8 = undefined;
        const from = std.fmt.bufPrint(&from_buf, "{f}", .{source}) catch "?";
        if (after.decode_errors > before.decode_errors) {
            logger.debug(log_source, "udp_undecodable", "undecodable datagram", .{ .from = from, .bytes = datagram.len, .reason = Gwmp.decode(datagram).err });
        } else {
            logger.debug(log_source, "udp_datagram", packetName(datagram), .{ .from = from, .bytes = datagram.len });
        }
        var text: [192]u8 = undefined;
        if (after.gateway_table_full > before.gateway_table_full)
            logger.warn(log_source, "udp_table_full", std.fmt.bufPrint(&text, "{s}: gateway table full; PULL_DATA not recorded", .{from}) catch "gateway table full", .{ .from = from });
        if (step.rejected) |r| {
            const hex = r.gateway.toHex();
            // The OCaml wording: operators and the CLI oracle match on it.
            const message = std.fmt.bufPrint(&text, "{s}: {s} from gateway {s} ignored: not on the allowlist{s}", .{
                from, packetName(datagram), hex[0..], if (r.first) " (repeats are logged at debug level)" else "",
            }) catch "gateway ignored: not on the allowlist";
            if (r.first) {
                logger.warn(log_source, "udp_rejected", message, .{ .from = from, .packet = packetName(datagram), .gateway = hex[0..] });
            } else {
                logger.debug(log_source, "udp_rejected", message, .{ .from = from, .packet = packetName(datagram), .gateway = hex[0..] });
            }
        }
        // Queue the uplink first: it never blocks, and the counters are
        // final before the acknowledgement leaves.
        if (step.uplink) |u| self.deliver(u);
        if (step.reply) |r| {
            if (self.send(r.destination, &r.datagram)) |reason| {
                var dst_buf: [64]u8 = undefined;
                const to = std.fmt.bufPrint(&dst_buf, "{f}", .{r.destination}) catch "?";
                logger.warn(log_source, "udp_reply_failed", std.fmt.bufPrint(&text, "reply to {s} failed: {s}", .{ to, reason }) catch "reply failed", .{ .to = to, .reason = reason });
            }
        }
    }

    fn deliver(self: *Listener, uplink: S.Uplink) void {
        const hex = switch (uplink) {
            inline else => |u| u.gateway.toHex(),
        };
        const json = switch (uplink) {
            inline else => |u| u.json,
        };
        logger.debug(log_source, "udp_payload", "gateway payload", .{ .gateway = hex[0..], .payload = json });
        if (self.uplinks.length() >= self.queue_capacity) return self.drop(&hex);
        const copy = self.gpa.dupe(u8, json) catch return self.drop(&hex);
        var owned = uplink;
        switch (owned) {
            inline else => |*u| u.json = copy,
        }
        var putter: core.Stream(QueuedUplink).Putter = undefined;
        // Below capacity on the loop thread: `add` never parks here.
        const added = self.uplinks.add(.{ .uplink = owned }, &putter);
        std.debug.assert(added);
    }

    fn drop(self: *Listener, hex: *const [16]u8) void {
        self.session.recordDroppedUplink();
        var text: [96]u8 = undefined;
        const message = std.fmt.bufPrint(&text, "uplink queue full ({d}); dropped uplink from gateway {s}", .{ self.queue_capacity, hex[0..] }) catch "uplink queue full";
        logger.warn(log_source, "udp_queue_full", message, .{ .capacity = self.queue_capacity, .gateway = hex[0..] });
    }

    /// Null when sent, otherwise the static failure reason.
    fn send(self: *Listener, destination: S.Address, datagram: []const u8) ?[]const u8 {
        var storage: posix.sockaddr.storage = undefined;
        const addr = toSockaddr(destination, &storage);
        self.socket.trySend(addr, datagram) catch |e| switch (e) {
            // The kernel buffer is full: queue a copy instead.
            error.WouldBlock => self.socket.send(addr, datagram, null) catch |e2| return @errorName(e2),
            else => return @errorName(e),
        };
        return null;
    }

    /// Sends a PULL_RESP carrying `json` to the gateway's latest fresh
    /// PULL_DATA source address.
    pub fn sendDownlink(self: *Listener, gateway: GatewayEui, json: []const u8) Result(void, Error) {
        var buf: S.DownlinkBuffer = undefined;
        const hex = gateway.toHex();
        const d = switch (self.session.downlink(self.now(), gateway, json, &buf)) {
            .ok => |d| d,
            .err => |e| {
                var reason: [96]u8 = undefined;
                logger.debug(log_source, "udp_downlink_refused", "downlink refused", .{ .gateway = hex[0..], .reason = std.fmt.bufPrint(&reason, "{f}", .{e}) catch "?" });
                return .{ .err = .{ .downlink = e } };
            },
        };
        logger.debug(log_source, "udp_pull_resp", "PULL_RESP", .{ .gateway = hex[0..], .bytes = d.datagram.len, .payload = json });
        if (self.send(d.destination, d.datagram)) |reason| return .{ .err = .{ .send_failed = reason } };
        return .{ .ok = {} };
    }

    /// `sendDownlink(gateway, Json.encodePullResp(txpk))`.
    pub fn sendTxpk(self: *Listener, gateway: GatewayEui, txpk: Json.Txpk) Allocator.Error!Result(void, Error) {
        const json = try Json.encodePullResp(self.gpa, txpk);
        defer self.gpa.free(json);
        return self.sendDownlink(gateway, json);
    }
};

fn packetName(datagram: []const u8) []const u8 {
    if (datagram.len < 4) return "short";
    return switch (datagram[3]) {
        0x00 => "PUSH_DATA",
        0x01 => "PUSH_ACK",
        0x02 => "PULL_DATA",
        0x03 => "PULL_RESP",
        0x04 => "PULL_ACK",
        0x05 => "TX_ACK",
        else => "unknown",
    };
}

fn fromSockaddr(raw: *const uv.SocketAddress) ?S.Address {
    switch (raw.sa_family) {
        posix.AF.INET => {
            const in: *const posix.sockaddr.in = @ptrCast(@alignCast(raw));
            return S.Address.v(std.mem.asBytes(&in.addr), std.mem.bigToNative(u16, in.port));
        },
        posix.AF.INET6 => {
            const in6: *const posix.sockaddr.in6 = @ptrCast(@alignCast(raw));
            return S.Address.v(&in6.addr, std.mem.bigToNative(u16, in6.port));
        },
        else => return null,
    }
}

fn toSockaddr(address: S.Address, storage: *posix.sockaddr.storage) *const uv.SocketAddress {
    storage.* = std.mem.zeroes(posix.sockaddr.storage);
    if (address.len == 4) {
        const in: *posix.sockaddr.in = @ptrCast(@alignCast(storage));
        in.* = .{ .port = std.mem.nativeToBig(u16, address.port), .addr = @bitCast(address.bytes[0..4].*) };
    } else {
        const in6: *posix.sockaddr.in6 = @ptrCast(@alignCast(storage));
        in6.* = .{ .port = std.mem.nativeToBig(u16, address.port), .flowinfo = 0, .addr = address.bytes, .scope_id = 0 };
    }
    return @ptrCast(storage);
}

// PORT STATUS
// source: lib/lorawan/udp_listener.ml (+ .mli)
// status: complete
// divergences: libuv instead of Eio: `create`/`of_socket` take the loop,
//   a `RunQueue` and a `Clock` (`Options`) and heap-allocate a `Listener`
//   (`destroy`); `run` starts receiving and returns, cancelling it is
//   `stop`; `Eio.Cancel.protect` is implicit (a receive callback finishes
//   before anything else runs); `of_socket` serves a `dup` of the fd
//   (libuv closes what it adopts) and takes over `session`; the uplink
//   queue holds owned JSON copies (`QueuedUplink.deinit`), and an uplink
//   whose copy cannot be allocated is dropped and counted; replies use
//   `uv_udp_try_send`, queueing a copy on `EAGAIN`; `Send_failed` carries
//   the error name; `Invalid_argument` → `error.InvalidArgument`;
//   `on_transmit_ready` → `TransmitReady` callback.
