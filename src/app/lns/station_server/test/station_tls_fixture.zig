//! Port of test/basic_station_server/station_tls_fixture.ml, extended with
//! the shared fixtures of the Station tests: a libuv loop with a mock clock,
//! a callback recorder, a WebSocket client over a raw socket (plaintext or
//! TLS through the test-only OpenSSL fixture), and the TLS material of
//! test/basic_station_server/station_tls_fixture.ml.
//!
//! Every wait pumps the loop and the client socket together and fails
//! after five seconds of real time (the OCaml runner's per-scenario
//! deadline). Not a test file: imported by the scenario tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const Bs = @import("lorawan").basic_station;
const G = @import("lorawan").gateway_core;
const core = @import("uv").async_core;
const Runtime = @import("uv").runtime.Runtime;
const Server = @import("../../station_server.zig");
const Service = Server.Service;

// ------------------------------------------------------------- TLS fixture

const FixtureClient = opaque {};
extern fn lw_tls_fixture_selfsigned(cn: [*:0]const u8, not_before: i64, not_after: i64, cert: *?[*]u8, cert_len: *usize, key: *?[*]u8, key_len: *usize) c_int;
extern fn lw_tls_fixture_free(pointer: ?*anyopaque) void;
extern fn lw_tls_fixture_der(pem: [*]const u8, len: usize, buffer: [*]u8, capacity: usize) i64;
extern fn lw_tls_fixture_client_new(fd: c_int, cert: ?[*]const u8, cert_len: usize, key: ?[*]const u8, key_len: usize) ?*FixtureClient;
extern fn lw_tls_fixture_client_free(client: *FixtureClient) void;
extern fn lw_tls_fixture_client_handshake(client: *FixtureClient) c_int;
extern fn lw_tls_fixture_client_write(client: *FixtureClient, data: [*]const u8, len: usize) i64;
extern fn lw_tls_fixture_client_read(client: *FixtureClient, buffer: [*]u8, capacity: usize) i64;

/// A self-signed P-256 certificate and key (PEM).
pub const Identity = struct {
    cert: []u8,
    key: []u8,

    /// `valid_from`/`valid_until` in Unix seconds.
    pub fn generate(common_name: [*:0]const u8, valid_from: i64, valid_until: i64) !Identity {
        var cert: ?[*]u8 = null;
        var key: ?[*]u8 = null;
        var cert_len: usize = 0;
        var key_len: usize = 0;
        if (lw_tls_fixture_selfsigned(common_name, valid_from, valid_until, &cert, &cert_len, &key, &key_len) != 0)
            return error.SkipZigTest; // built without OpenSSL
        return .{ .cert = cert.?[0..cert_len], .key = key.?[0..key_len] };
    }

    pub fn deinit(self: Identity) void {
        lw_tls_fixture_free(self.cert.ptr);
        lw_tls_fixture_free(self.key.ptr);
    }

    pub fn der(self: Identity, buffer: []u8) []const u8 {
        const len = lw_tls_fixture_der(self.cert.ptr, self.cert.len, buffer.ptr, buffer.len);
        std.debug.assert(len > 0 and len <= buffer.len);
        return buffer[0..@intCast(len)];
    }
};

/// `Station_tls_fixture.configs`: a server for CN station.test, valid
/// from 0 to 2_000_000_000.
pub fn serverIdentity() !Identity {
    return Identity.generate("station.test", 0, 2_000_000_000);
}

// --------------------------------------------------------------- the loop

pub const Loop = struct {
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    runtime: Runtime = undefined,
    mock: core.MockClock = undefined,

    /// Must not move after `init`.
    pub fn init(self: *Loop) !void {
        self.loop = try uv.Loop.init(&self.loop_storage);
        errdefer self.loop.close() catch {};
        try self.runtime.init(self.loop);
        self.mock = .init(&self.runtime.queue);
    }

    pub fn pump(self: *Loop) void {
        self.loop.run(.nowait) catch {};
    }

    /// Mono time in milliseconds (`Eio_mock.Clock.Mono.set_time`).
    pub fn setMs(self: *Loop, ms: u64) void {
        self.mock.set(ms * std.time.ns_per_ms);
        self.pump();
    }

    /// `Eio_mock.Clock.Mono.advance`: to the earliest armed timer.
    pub fn advance(self: *Loop) void {
        if (self.mock.timers.earliest()) |deadline| self.mock.set(deadline);
        self.pump();
    }

    pub fn deinit(self: *Loop) void {
        self.runtime.close(null);
        var spins: usize = 0;
        while (self.loop.alive() and spins < 10_000) : (spins += 1) self.pump();
        self.loop.close() catch {};
    }
};

pub fn waitUntil(loop: *Loop, context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
    const start = nowNs();
    while (!done(context)) {
        loop.pump();
        if (done(context)) return;
        sleepMs(1);
        if (nowNs() - start > 5 * std.time.ns_per_s) return error.Timeout;
    }
}

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn sleepMs(ms: u31) void {
    var fds = [_]std.c.pollfd{};
    _ = std.c.poll(&fds, 0, ms);
}

// --------------------------------------------------------------- recorder

pub const Close = struct { router: ?u64, termination: Server.Termination };
pub const OutcomeEvent = struct { router: u64, diid: i64, outcome: Server.Outcome };

pub const SubmitMode = enum { record, block, isolated };

/// The scenario callbacks (`callbacks ~on_close` and its `configure`d
/// variants).
pub const Recorder = struct {
    gpa: Allocator,
    closes: std.ArrayList(Close) = .empty,
    closes_taken: usize = 0,
    outcomes: std.ArrayList(OutcomeEvent) = .empty,
    outcomes_taken: usize = 0,
    transmit_ready: usize = 0,
    confirmed: usize = 0,
    setup: Service.RouterSetup,
    /// `router_config` answers for every router, not only router 1.
    any_router: bool = false,
    /// `downlink_confirmations`: "second" → 2, anything else → 1.
    confirmations_auth: bool = false,
    submit_mode: SubmitMode = .record,
    submissions: std.ArrayList(Uplink) = .empty,
    submissions_taken: usize = 0,
    submitted: usize = 0,
    blocked: ?*Service.Submission = null,
    blocked_cancelled: bool = false,
    cancel_hook: core.Cancel.Hook = .{ .fire = onBlockedCancelled },
    service: ?*Service = null,
    on_timesync: ?*const fn (*Recorder, u64) void = null,
    certificate: ?*const Server.CertificateCredentials = null,

    /// An uplink with its payload copied.
    pub const Uplink = struct { uplink: G.Uplink, payload: []u8 };

    pub fn deinit(self: *Recorder) void {
        self.closes.deinit(self.gpa);
        self.outcomes.deinit(self.gpa);
        for (self.submissions.items) |s| self.gpa.free(s.payload);
        self.submissions.deinit(self.gpa);
    }

    pub fn callbacks(self: *Recorder) Service.Callbacks {
        return .{
            .context = self,
            .authentication = if (self.certificate) |c| .{ .client_certificate = c } else .bearer,
            .authenticate = authenticate,
            .router_config = routerConfig,
            .submit_uplink = submitUplink,
            .on_message = onMessage,
            .on_outcome = onOutcome,
            .on_close = onClose,
        };
    }

    fn of(ctx: *anyopaque) *Recorder {
        return @ptrCast(@alignCast(ctx));
    }

    fn authenticate(ctx: *anyopaque, bearer: []const u8) ?u64 {
        const self = of(ctx);
        if (self.confirmations_auth) return if (std.mem.eql(u8, bearer, "second")) 2 else 1;
        if (std.mem.eql(u8, bearer, "test-router")) return 1;
        if (std.mem.eql(u8, bearer, "unknown")) return 3;
        return null;
    }

    fn routerConfig(ctx: *anyopaque, gateway: u64) ?Service.RouterSetup {
        const self = of(ctx);
        if (self.any_router or gateway == 1) return self.setup;
        return null;
    }

    fn submitUplink(ctx: *anyopaque, submission: *Service.Submission) void {
        const self = of(ctx);
        switch (self.submit_mode) {
            .record => {
                self.submitted += 1;
                self.record(submission.uplink);
                submission.done();
            },
            .block => {
                // `drain`: the first submission waits for `release`.
                self.submitted += 1;
                self.blocked = submission;
            },
            .isolated => {
                // Room for one; router 1's next submission never returns.
                if (self.submissions.items.len - self.submissions_taken == 0) {
                    self.record(submission.uplink);
                    submission.done();
                } else if (submission.uplink.gateway == 1 and self.blocked == null) {
                    self.blocked = submission;
                    submission.cancel.register(&self.cancel_hook) catch unreachable;
                } else {
                    // `Eio.Stream.add` on a full stream: blocks as well.
                    self.record(submission.uplink);
                    submission.done();
                }
            },
        }
    }

    fn onBlockedCancelled(hook: *core.Cancel.Hook) void {
        const self: *Recorder = @fieldParentPtr("cancel_hook", hook);
        self.blocked_cancelled = true;
        self.blocked = null;
    }

    pub fn release(self: *Recorder) void {
        const s = self.blocked orelse return;
        self.blocked = null;
        s.done();
    }

    fn record(self: *Recorder, uplink: G.Uplink) void {
        const payload = self.gpa.dupe(u8, uplink.phy_payload) catch @panic("OOM");
        var copy = uplink;
        copy.phy_payload = payload;
        self.submissions.append(self.gpa, .{ .uplink = copy, .payload = payload }) catch @panic("OOM");
    }

    fn onMessage(ctx: *anyopaque, gateway: u64, message: Bs.Incoming) void {
        const self = of(ctx);
        switch (message) {
            .timesync_request => if (self.on_timesync) |hook| hook(self, gateway),
            else => {},
        }
    }

    fn onOutcome(ctx: *anyopaque, gateway: u64, diid: i64, outcome: Server.Outcome) void {
        const self = of(ctx);
        self.outcomes.append(self.gpa, .{ .router = gateway, .diid = diid, .outcome = outcome }) catch @panic("OOM");
    }

    fn onClose(ctx: *anyopaque, gateway: ?u64, termination: Server.Termination) void {
        const self = of(ctx);
        self.closes.append(self.gpa, .{ .router = gateway, .termination = termination }) catch @panic("OOM");
    }

    pub fn onTransmitReady(ctx: *anyopaque, gateway: u64) void {
        const self = of(ctx);
        std.testing.expectEqual(@as(u64, 1), gateway) catch @panic("transmit-ready router");
        self.transmit_ready += 1;
    }

    pub fn confirmHook(self: *Recorder) Service.Confirm {
        return .{ .context = self, .run = struct {
            fn run(ctx: *anyopaque) void {
                of(ctx).confirmed += 1;
            }
        }.run };
    }

    /// `event ()`: the next close, waiting for it.
    pub fn event(self: *Recorder, loop: *Loop) !Close {
        try waitUntil(loop, self, struct {
            fn ready(r: *Recorder) bool {
                return r.closes.items.len > r.closes_taken;
            }
        }.ready);
        self.closes_taken += 1;
        return self.closes.items[self.closes_taken - 1];
    }

    pub fn nextOutcome(self: *Recorder, loop: *Loop) !OutcomeEvent {
        try waitUntil(loop, self, struct {
            fn ready(r: *Recorder) bool {
                return r.outcomes.items.len > r.outcomes_taken;
            }
        }.ready);
        self.outcomes_taken += 1;
        return self.outcomes.items[self.outcomes_taken - 1];
    }

    pub fn nextSubmission(self: *Recorder, loop: *Loop) !G.Uplink {
        try waitUntil(loop, self, struct {
            fn ready(r: *Recorder) bool {
                return r.submissions.items.len > r.submissions_taken;
            }
        }.ready);
        self.submissions_taken += 1;
        return self.submissions.items[self.submissions_taken - 1].uplink;
    }

    pub fn expectEvent(self: *Recorder, loop: *Loop, gateway: ?u64, termination: Server.Termination) !void {
        const close = try self.event(loop);
        try std.testing.expectEqual(gateway, close.router);
        if (!close.termination.eql(termination)) {
            std.debug.print("expected {s}, got {s}\n", .{ termination.label(), close.termination.label() });
            return error.TestExpectedEqual;
        }
    }
};

// ----------------------------------------------------------------- client

pub const Frame = struct { opcode: u4, final: bool, content: []const u8 };

pub const Client = struct {
    gpa: Allocator,
    loop: *Loop,
    fd: c_int,
    tls: ?*FixtureClient = null,
    input: std.ArrayList(u8) = .empty,
    eof: bool = false,
    status: u16 = 0,
    last: std.ArrayList(u8) = .empty,

    pub const TlsOptions = struct {
        cert: ?[]const u8 = null,
        key: ?[]const u8 = null,
    };

    /// Connects to 127.0.0.1:`port` (TLS when `tls` is given) without
    /// sending anything.
    pub fn open(gpa: Allocator, loop: *Loop, port: u16, tls: ?TlsOptions) !*Client {
        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.Socket;
        errdefer _ = std.c.close(fd);
        var addr: std.c.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, port),
            .addr = std.mem.nativeToBig(u32, 0x7f000001),
        };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return error.Connect;
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
        const self = try gpa.create(Client);
        self.* = .{ .gpa = gpa, .loop = loop, .fd = fd };
        if (tls) |options| {
            self.tls = lw_tls_fixture_client_new(
                fd,
                if (options.cert) |c| c.ptr else null,
                if (options.cert) |c| c.len else 0,
                if (options.key) |k| k.ptr else null,
                if (options.key) |k| k.len else 0,
            ) orelse return error.SkipZigTest;
        }
        return self;
    }

    /// `connect … request`: sends the request and reads the HTTP response.
    pub fn connect(gpa: Allocator, loop: *Loop, port: u16, tls: ?TlsOptions, request_bytes: []const u8) !*Client {
        const self = try open(gpa, loop, port, tls);
        errdefer self.close();
        if (self.tls != null) try self.handshake();
        try self.raw(request_bytes);
        try self.readResponse();
        return self;
    }

    /// 1 when the handshake completed, error.Rejected when it failed.
    pub fn handshake(self: *Client) !void {
        const start = nowNs();
        while (true) {
            switch (lw_tls_fixture_client_handshake(self.tls.?)) {
                1 => return,
                0 => {},
                else => return error.Rejected,
            }
            self.loop.pump();
            sleepMs(1);
            if (nowNs() - start > 5 * std.time.ns_per_s) return error.Timeout;
        }
    }

    pub fn close(self: *Client) void {
        if (self.tls) |t| lw_tls_fixture_client_free(t);
        _ = std.c.close(self.fd);
        self.input.deinit(self.gpa);
        self.last.deinit(self.gpa);
        self.gpa.destroy(self);
        // Let the server observe the end of stream.
    }

    /// Reads what is available without waiting. False when nothing came.
    fn fill(self: *Client) !bool {
        if (self.eof) return false;
        var buf: [16384]u8 = undefined;
        const n: i64 = if (self.tls) |t|
            lw_tls_fixture_client_read(t, &buf, buf.len)
        else blk: {
            const r = std.c.read(self.fd, &buf, buf.len);
            if (r < 0) break :blk if (std.c._errno().* == @backingInt(std.c.E.AGAIN)) 0 else -2;
            break :blk if (r == 0) -1 else r;
        };
        if (n > 0) {
            try self.input.appendSlice(self.gpa, buf[0..@intCast(n)]);
            return true;
        }
        if (n == -1 or n == -2) {
            self.eof = true;
            return true;
        }
        return false;
    }

    fn wait(self: *Client, context: anytype, comptime done: fn (@TypeOf(context)) anyerror!bool) !void {
        const start = nowNs();
        while (true) {
            while (try self.fill()) {}
            if (try done(context)) return;
            self.loop.pump();
            while (try self.fill()) {}
            if (try done(context)) return;
            sleepMs(1);
            if (nowNs() - start > 5 * std.time.ns_per_s) return error.Timeout;
        }
    }

    /// Everything the server sends until it closes, for plain HTTP.
    pub fn readToEof(self: *Client) ![]const u8 {
        try self.wait(self, struct {
            fn done(c: *Client) !bool {
                return c.eof;
            }
        }.done);
        return self.input.items;
    }

    pub fn raw(self: *Client, bytes: []const u8) !void {
        var rest = bytes;
        const start = nowNs();
        while (rest.len > 0) {
            const n: i64 = if (self.tls) |t|
                lw_tls_fixture_client_write(t, rest.ptr, rest.len)
            else blk: {
                const r = std.c.write(self.fd, rest.ptr, rest.len);
                if (r < 0) break :blk if (std.c._errno().* == @backingInt(std.c.E.AGAIN)) 0 else -1;
                break :blk r;
            };
            if (n < 0) return error.WriteFailed;
            rest = rest[@intCast(n)..];
            if (rest.len > 0) {
                self.loop.pump();
                sleepMs(1);
                if (nowNs() - start > 5 * std.time.ns_per_s) return error.Timeout;
            }
        }
        self.loop.pump();
    }

    fn readResponse(self: *Client) !void {
        try self.wait(self, struct {
            fn done(c: *Client) !bool {
                return std.mem.indexOf(u8, c.input.items, "\r\n\r\n") != null or c.eof;
            }
        }.done);
        const end = std.mem.indexOf(u8, self.input.items, "\r\n\r\n") orelse return error.ExpectedHttpResponse;
        const head = self.input.items[0..end];
        if (!std.mem.startsWith(u8, head, "HTTP/1.1 ") or head.len < 12) return error.ExpectedHttpResponse;
        self.status = try std.fmt.parseInt(u16, head[9..12], 10);
        const rest = self.input.items.len - (end + 4);
        std.mem.copyForwards(u8, self.input.items[0..rest], self.input.items[end + 4 ..]);
        self.input.shrinkRetainingCapacity(rest);
    }

    /// An unmasked server frame from `input`, or null.
    fn parseFrame(self: *Client) !?Frame {
        const b = self.input.items;
        if (b.len < 2) return null;
        if (b[1] & 0x80 != 0) return error.MaskedServerFrame;
        var len: usize = b[1] & 0x7f;
        var offset: usize = 2;
        if (len == 126) {
            if (b.len < 4) return null;
            len = std.mem.readInt(u16, b[2..4], .big);
            offset = 4;
        } else if (len == 127) {
            if (b.len < 10) return null;
            len = @intCast(std.mem.readInt(u64, b[2..10], .big));
            offset = 10;
        }
        if (b.len < offset + len) return null;
        self.last.clearRetainingCapacity();
        try self.last.appendSlice(self.gpa, b[offset..][0..len]);
        const f: Frame = .{ .opcode = @truncate(b[0]), .final = b[0] & 0x80 != 0, .content = self.last.items };
        const rest = b.len - offset - len;
        std.mem.copyForwards(u8, self.input.items[0..rest], b[offset + len ..]);
        self.input.shrinkRetainingCapacity(rest);
        return f;
    }

    /// The next frame; `error.EndOfStream` at end of stream (OCaml
    /// `End_of_file`). The content lives until the next call.
    pub fn recv(self: *Client) !Frame {
        try self.wait(self, struct {
            fn done(c: *Client) !bool {
                if (c.input.items.len >= 2) {
                    const b = c.input.items;
                    var need: usize = 2 + (b[1] & 0x7f);
                    if (b[1] & 0x7f == 126) need = if (b.len >= 4) 4 + @as(usize, std.mem.readInt(u16, b[2..4], .big)) else 4;
                    if (b[1] & 0x7f == 127) need = if (b.len >= 10) 10 + @as(usize, @intCast(std.mem.readInt(u64, b[2..10], .big))) else 10;
                    if (b.len >= need) return true;
                }
                return c.eof;
            }
        }.done);
        return (try self.parseFrame()) orelse error.EndOfStream;
    }

    pub fn recvText(self: *Client) ![]const u8 {
        const f = try self.recv();
        if (f.opcode != 1 or !f.final) {
            std.debug.print("expected final text frame, received opcode {d}\n", .{f.opcode});
            return error.ExpectedText;
        }
        return f.content;
    }

    pub fn recvClose(self: *Client, code: u16) !void {
        const f = try self.recv();
        try std.testing.expectEqual(@as(u4, 8), f.opcode);
        try std.testing.expect(f.content.len >= 2);
        try std.testing.expectEqual(code, std.mem.readInt(u16, f.content[0..2], .big));
    }

    pub fn expectEof(self: *Client) !void {
        if (self.recv()) |_| return error.ExpectedEndOfStream else |err| if (err != error.EndOfStream) return err;
    }

    /// A masked client frame (mask bytes 0x31, as the OCaml `mode`).
    pub fn sendFrame(self: *Client, opcode: u4, final: bool, content: []const u8) !void {
        try self.raw(try encodeClientFrame(self.gpa, opcode, final, content, &self.last));
    }

    pub fn sendText(self: *Client, content: []const u8) !void {
        try self.sendFrame(1, true, content);
    }

    pub fn sendClose(self: *Client, code: u16) !void {
        try self.sendFrame(8, true, &std.mem.toBytes(std.mem.nativeToBig(u16, code)));
    }

    /// `close client`.
    pub fn closeNormally(self: *Client) !void {
        try self.sendClose(1000);
        try self.recvClose(1000);
    }
};

/// Encodes into `scratch` (cleared first).
pub fn encodeClientFrame(gpa: Allocator, opcode: u4, final: bool, content: []const u8, scratch: *std.ArrayList(u8)) ![]const u8 {
    scratch.clearRetainingCapacity();
    try appendClientFrame(gpa, scratch, opcode, final, content);
    return scratch.items;
}

pub fn appendClientFrame(gpa: Allocator, out: *std.ArrayList(u8), opcode: u4, final: bool, content: []const u8) !void {
    try out.append(gpa, (if (final) @as(u8, 0x80) else 0) | opcode);
    if (content.len < 126) {
        try out.append(gpa, 0x80 | @as(u8, @intCast(content.len)));
    } else if (content.len < 1 << 16) {
        try out.append(gpa, 0x80 | 126);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(content.len))));
    } else {
        try out.append(gpa, 0x80 | 127);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u64, content.len)));
    }
    try out.appendSlice(gpa, "1111");
    for (content) |c| try out.append(gpa, c ^ 0x31);
}

// ---------------------------------------------------------------- service

pub const router: u64 = 1;
pub const data_path = "/lns/gateway/0000000000000001";
pub const discovery_path = "/lns/router-info";
pub const unavailable_rates: [16]Bs.DataRate = @splat(.unavailable);

/// The OCaml `router_config` fixture.
pub fn routerConfigFixture(gpa: Allocator) !Bs.RouterConfig {
    const none: [8]?Bs.Channel = @splat(null);
    const chips = [_]Bs.Sx1301Conf{.{ .radio_0 = null, .radio_1 = null, .chan_fsk = null, .chan_lora_std = null, .chan_multi_sf = &none }};
    return switch (try Bs.routerConfig(gpa, .{
        .region = "EU868",
        .freq_range = .{ 863000000, 870000000 },
        .data_rates = &unavailable_rates,
        .concentrators = &chips,
    })) {
        .ok => |c| c,
        .err => error.RouterConfig,
    };
}

pub fn config(security: Service.Security) Service.Config {
    return .{
        .bind_address = "127.0.0.1",
        .bind_port = 0,
        .security = security,
        .public_wss_base = "wss://station.test/lns/",
        .mux = 2,
        .max_frame_bytes = 1024,
        .max_connections = 4,
        .outbound_capacity = 2,
        .pending_capacity = 3,
        .handshake_timeout_s = 5,
    };
}

pub fn wallNow() f64 {
    return 1_700_000_000.125;
}

pub fn request(buffer: []u8, path: []const u8, token: []const u8, websocket_version: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "GET {s} HTTP/1.1\r\n" ++
        "Host: station.test\r\n" ++
        "Authorization: Bearer {s}\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Sec-WebSocket-Version: {s}\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "\r\n", .{ path, token, websocket_version }) catch unreachable;
}

pub fn version(buffer: []u8, protocol: u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"msgtype\":\"version\",\"station\":\"fixture\",\"firmware\":\"\",\"package\":\"\",\"model\":\"\",\"protocol\":{d},\"features\":\"\"}}", .{protocol}) catch unreachable;
}

pub const timesync = "{\"msgtype\":\"timesync\",\"txtime\":17}";

/// `enable_config`.
pub fn enableConfig(client: *Client, router_config_json: []const u8) !void {
    try std.testing.expectEqual(@as(u16, 101), client.status);
    var buf: [256]u8 = undefined;
    try client.sendText(version(&buf, 2));
    const expected = try std.fmt.allocPrint(client.gpa, "{s}", .{router_config_json});
    defer client.gpa.free(expected);
    // `encode_server_message (Router_config c)` is the configuration JSON.
    try std.testing.expectEqualStrings(expected, try client.recvText());
    try client.sendFrame(9, true, "ready");
    const pong = try client.recv();
    try std.testing.expectEqual(@as(u4, 10), pong.opcode);
    try std.testing.expectEqualStrings("ready", pong.content);
}

/// `barrier`: a ping round trip.
pub fn barrier(client: *Client, content: []const u8) !void {
    try client.sendFrame(9, true, content);
    const pong = try client.recv();
    try std.testing.expectEqual(@as(u4, 10), pong.opcode);
    try std.testing.expectEqualStrings(content, pong.content);
}

/// A running service on its own loop (`with_service`).
pub const Fixture = struct {
    gpa: Allocator,
    loop: Loop = .{},
    recorder: Recorder,
    service: Service = undefined,
    router_config: Bs.RouterConfig,
    tls: ?uv.TlsServer = null,
    identity: ?Identity = null,

    pub const Options = struct {
        tls: bool = false,
        config: ?Service.Config = null,
        utc_gps_offset_s: i64 = 18,
        transmit_ready: bool = false,
        /// Replaces the router configuration and its DR table.
        setup: ?Service.RouterSetup = null,
    };

    /// Must not move after `init`.
    pub fn init(self: *Fixture, gpa: Allocator, options: Options) !void {
        const rc = try routerConfigFixture(gpa);
        errdefer rc.deinit(gpa);
        self.* = .{
            .gpa = gpa,
            .router_config = rc,
            .recorder = .{ .gpa = gpa, .setup = options.setup orelse .{ .config = rc, .data_rates = &unavailable_rates } },
        };
        errdefer self.recorder.deinit();
        try self.loop.init();
        errdefer self.loop.deinit();
        var security: Service.Security = .loopback_plaintext;
        if (options.tls) {
            // Skips the test (error.SkipZigTest) in builds without OpenSSL.
            const id = try serverIdentity();
            errdefer id.deinit();
            self.identity = id;
            const server = try uv.TlsServer.init(.{ .cert_pem = id.cert, .key_pem = id.key });
            errdefer server.deinit();
            self.tls = server;
            security = .{ .wss = server };
        }
        var cfg = options.config orelse config(security);
        cfg.security = security;
        try self.service.init(gpa, self.loop.loop, cfg, self.recorder.callbacks(), .{
            .queue = &self.loop.runtime.queue,
            .clock = self.loop.mock.clock(),
            .wall_now = wallNow,
            .utc_gps_offset_s = options.utc_gps_offset_s,
            .on_transmit_ready = if (options.transmit_ready) Recorder.onTransmitReady else null,
        });
        self.recorder.service = &self.service;
    }

    pub fn tlsOptions(self: *const Fixture) ?Client.TlsOptions {
        return if (self.tls != null) .{} else null;
    }

    pub fn connect(self: *Fixture, path: []const u8, token: []const u8) !*Client {
        var buf: [512]u8 = undefined;
        return Client.connect(self.gpa, &self.loop, self.service.listeningPort(), self.tlsOptions(), request(&buf, path, token, "13"));
    }

    pub fn deinit(self: *Fixture) void {
        self.service.cancel();
        var spins: usize = 0;
        while (self.service.connections.items.len > 0 and spins < 1000) : (spins += 1) self.loop.pump();
        for (0..20) |_| self.loop.pump();
        self.service.deinit();
        if (self.tls) |t| t.deinit();
        if (self.identity) |id| id.deinit();
        self.loop.deinit();
        self.recorder.deinit();
        self.router_config.deinit(self.gpa);
    }
};
