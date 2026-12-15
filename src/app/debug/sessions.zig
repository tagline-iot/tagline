//! Debug sessions (ADR-0013 Sessions and access): one debug run per
//! session, driven by one WebSocket client.
//!
//! `create` resolves the target and mints a session with a token. The
//! token admits one WebSocket connection; the run starts when it opens and
//! stops when it closes. The session ends when the run has ended and the
//! socket is closed.
//!
//! Threads: the manager runs on the event-loop thread, the run on its own.
//! Each session has an inbox (client messages for the run) and an outbox
//! (the run's messages for the client), guarded by the manager's mutex.
//! The run waits on the session's condition for client messages. Its
//! messages, and its end, wake the loop through a uv_async, which writes
//! them to the socket.
//!
//! Limits: sessions per tenant and per server, time without a client
//! message, and time in total. A session past a limit is closed and its
//! run aborted.

const std = @import("std");

const logger_mod = @import("../../lib/logger.zig");
const time_mod = @import("../../lib/time.zig");
const uv_mod = @import("../../lib/uv.zig");
const context_mod = @import("../../lib/http/context.zig");
const stream_mod = @import("../../lib/http/stream.zig");
const service_mod = @import("../functions/service.zig");
const functions = @import("functions");

const Stream = stream_mod.Stream;
const DebugRun = service_mod.DebugRun;

pub const Config = struct {
    max_sessions: usize = 4,
    max_sessions_per_tenant: usize = 1,
    /// A session with no client message for this long is closed.
    idle_ms: i64 = 10 * 60_000,
    /// A session is closed this long after it was created.
    total_ms: i64 = 30 * 60_000,
    /// How often the limits are checked.
    check_interval_ms: u64 = 1_000,
    /// The largest message a client may send.
    max_message_bytes: usize = 1024 * 1024,
    /// Messages queued either way, not yet taken, above which the session
    /// is closed.
    max_queued_bytes: usize = 16 * 1024 * 1024,
    clock: *const fn () i64 = time_mod.milliTimestamp,
};

pub const CreateError = error{ TooManySessions, TenantBusy };

pub const ClaimError = error{ SessionNotFound, InvalidToken, AlreadyConnected };

/// What `create` hands back; the token is shown once.
pub const Created = struct {
    id: [32]u8,
    token: [64]u8,
    expires_at_ms: i64,
};

/// WebSocket close codes the manager sends.
const close_normal: u16 = 1000;
const close_protocol: u16 = 1002;
const close_unsupported: u16 = 1003;
const close_invalid_data: u16 = 1007;
const close_policy: u16 = 1008;
const close_too_large: u16 = 1009;
const close_internal: u16 = 1011;

const Session = struct {
    manager: *Manager,
    id: [32]u8,
    token: [64]u8,
    tenant: []u8,
    created_ms: i64,
    expires_at_ms: i64,
    last_client_ms: i64,
    /// Prepared at `create`, started when the socket opens; null once joined.
    run: ?*DebugRun,
    started: bool = false,
    token_used: bool = false,
    /// The open socket (loop thread).
    stream: ?*Stream = null,
    /// Admitted, and the stream not yet opened: `onOpen` or `onClose`
    /// will still come.
    awaiting_open: bool = false,
    /// The socket was closed, or will never open.
    stream_done: bool = false,
    reader: stream_mod.FrameReader,
    fragments: std.ArrayList(u8) = .empty,
    fragment_opcode: ?stream_mod.Opcode = null,

    // Shared with the run's thread; guarded by the manager's mutex.
    inbox: std.ArrayList([]u8) = .empty,
    inbox_bytes: usize = 0,
    outbox: std.ArrayList([]u8) = .empty,
    outbox_bytes: usize = 0,
    /// The client is gone or the session was closed: the run aborts.
    client_gone: bool = false,
    run_ended: bool = false,
    arrived: std.Io.Condition = .init,

    fn deinit(self: *Session, allocator: std.mem.Allocator) void {
        for (self.inbox.items) |message| allocator.free(message);
        self.inbox.deinit(allocator);
        for (self.outbox.items) |message| allocator.free(message);
        self.outbox.deinit(allocator);
        self.reader.deinit(allocator);
        self.fragments.deinit(allocator);
        allocator.free(self.tenant);
        allocator.destroy(self);
    }

    fn channel(self: *Session) functions.debug.Channel {
        return .{ .context = self, .vtable = &Manager.channel_vtable };
    }
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    config: Config,
    service: *service_mod.Service,
    io_backend: std.Io.Threaded,
    mutex: std.Io.Mutex = .init,
    /// Loop thread; entries are read by run threads only through their own
    /// session.
    sessions: std.ArrayList(*Session) = .empty,
    async_handle: ?uv_mod.Async = null,
    timer: ?uv_mod.Timer = null,

    pub fn create(allocator: std.mem.Allocator, service: *service_mod.Service, config: Config) !*Manager {
        const self = try allocator.create(Manager);
        self.* = .{ .allocator = allocator, .config = config, .service = service, .io_backend = std.Io.Threaded.init(allocator, .{}) };
        return self;
    }

    /// Start checking the limits and writing runs' messages. Call on the
    /// event-loop thread.
    pub fn start(self: *Manager, loop: uv_mod.Loop) !void {
        // libuv handles outlive `destroy` until their close callbacks run.
        const async_memory = try std.heap.c_allocator.create(uv_mod.c.uv_async_t);
        self.async_handle = uv_mod.Async.init(async_memory, loop, onAsync) catch |err| {
            std.heap.c_allocator.destroy(async_memory);
            return err;
        };
        self.async_handle.?.setData(self);
        const timer_memory = try std.heap.c_allocator.create(uv_mod.c.uv_timer_t);
        self.timer = uv_mod.Timer.init(timer_memory, loop) catch |err| {
            std.heap.c_allocator.destroy(timer_memory);
            return err;
        };
        self.timer.?.setData(self);
        try self.timer.?.start(onTimer, self.config.check_interval_ms, self.config.check_interval_ms);
    }

    /// Close every session, abort and wait for their runs, and free
    /// everything. Call on the event-loop thread, before the service stops
    /// its tenants.
    pub fn destroy(self: *Manager) void {
        for (self.sessions.items) |session| {
            self.abandon(session, close_normal);
            self.lock();
            session.client_gone = true;
            session.arrived.broadcast(self.io());
            self.unlock();
        }
        for (self.sessions.items) |session| self.release(session);
        self.sessions.deinit(self.allocator);
        if (self.timer) |timer| timer.closeWith(onTimerClosed);
        if (self.async_handle) |handle| handle.close(onAsyncClosed);
        self.io_backend.deinit();
        self.allocator.destroy(self);
    }

    fn io(self: *Manager) std.Io {
        return self.io_backend.io();
    }

    fn lock(self: *Manager) void {
        self.mutex.lockUncancelable(self.io());
    }

    fn unlock(self: *Manager) void {
        self.mutex.unlock(self.io());
    }

    fn wake(self: *Manager) void {
        if (self.async_handle) |handle| handle.send() catch {};
    }

    // --- the admin API (loop thread) -----------------------------------------------

    /// Mint a session for `target`. Fails with the service's errors when
    /// the target cannot be resolved.
    pub fn open(self: *Manager, tenant: []const u8, target: service_mod.DebugTarget) !Created {
        if (self.sessions.items.len >= self.config.max_sessions) return error.TooManySessions;
        var for_tenant: usize = 0;
        for (self.sessions.items) |session| {
            if (std.mem.eql(u8, session.tenant, tenant)) for_tenant += 1;
        }
        if (for_tenant >= self.config.max_sessions_per_tenant) return error.TenantBusy;

        const run = try self.service.prepareDebug(tenant, target);
        errdefer run.discard();
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        const now = self.config.clock();
        session.* = .{
            .manager = self,
            .id = undefined,
            .token = undefined,
            .tenant = try self.allocator.dupe(u8, tenant),
            .created_ms = now,
            .expires_at_ms = now + self.config.total_ms,
            .last_client_ms = now,
            .run = run,
            .reader = stream_mod.FrameReader.init(self.config.max_message_bytes),
        };
        errdefer self.allocator.free(session.tenant);
        randomHex(&session.id);
        randomHex(&session.token);
        try self.sessions.append(self.allocator, session);
        logger_mod.info("debug", "session_created", "debug session created", .{ .tenant_id = tenant, .session = &session.id, .invocation_id = run.invocationId() });
        return .{ .id = session.id, .token = session.token, .expires_at_ms = session.expires_at_ms };
    }

    /// Close a session and abort its run. Returns false if there is none.
    pub fn close(self: *Manager, tenant: []const u8, id: []const u8) bool {
        const session = self.find(tenant, id) orelse return false;
        self.end(session, close_normal, "closed");
        return true;
    }

    /// Sessions open now, for a tenant or for all when null.
    pub fn count(self: *const Manager, tenant: ?[]const u8) usize {
        const name = tenant orelse return self.sessions.items.len;
        var n: usize = 0;
        for (self.sessions.items) |session| {
            if (std.mem.eql(u8, session.tenant, name)) n += 1;
        }
        return n;
    }

    // --- the WebSocket (loop thread) ---------------------------------------------------

    /// Admit the WebSocket connection `token` was minted for. The handler
    /// must have set the upgrade's status and headers; the run starts when
    /// the stream opens.
    pub fn connect(self: *Manager, ctx: *context_mod.Context, tenant: []const u8, id: []const u8, token: []const u8) ClaimError!void {
        const session = self.find(tenant, id) orelse return error.SessionNotFound;
        if (token.len != session.token.len or !constantTimeEql(token, &session.token)) return error.InvalidToken;
        if (session.token_used) return error.AlreadyConnected;
        session.token_used = true;
        session.awaiting_open = true;
        ctx.openStream(.{ .context = session, .on_open = onOpen, .on_data = onData, .on_close = onClose });
    }

    fn find(self: *Manager, tenant: []const u8, id: []const u8) ?*Session {
        for (self.sessions.items) |session| {
            if (std.mem.eql(u8, session.tenant, tenant) and std.mem.eql(u8, &session.id, id)) return session;
        }
        return null;
    }

    fn onOpen(raw: *anyopaque, stream: *Stream) void {
        const session: *Session = @ptrCast(@alignCast(raw));
        const self = session.manager;
        stream.max_queued_bytes = self.config.max_queued_bytes;
        session.awaiting_open = false;
        session.stream = stream;
        session.last_client_ms = self.config.clock();
        const run = session.run orelse return self.end(session, close_normal, "closed");
        if (session.client_gone) return self.end(session, close_normal, "closed");
        run.start(session.channel(), .{ .context = session, .ended = onRunEnded }) catch |err| {
            logger_mod.err("debug", "run_start_failed", "could not start the debug run", .{ .tenant_id = session.tenant, .error_name = @errorName(err) });
            return self.end(session, close_internal, "failed");
        };
        session.started = true;
        logger_mod.info("debug", "session_connected", "a debugger connected", .{ .tenant_id = session.tenant, .session = &session.id });
    }

    fn onClose(raw: *anyopaque, stream: *Stream) void {
        _ = stream;
        const session: *Session = @ptrCast(@alignCast(raw));
        const self = session.manager;
        session.awaiting_open = false;
        session.stream = null;
        session.stream_done = true;
        self.lock();
        session.client_gone = true;
        session.arrived.broadcast(self.io());
        self.unlock();
        self.reap(session);
    }

    fn onData(raw: *anyopaque, stream: *Stream, bytes: []const u8) void {
        const session: *Session = @ptrCast(@alignCast(raw));
        const self = session.manager;
        session.reader.feed(self.allocator, bytes) catch return self.closeSocket(session, close_too_large);
        while (!stream.closed) {
            const frame = (session.reader.next() catch |err| return self.closeSocket(session, if (err == error.MessageTooLarge) close_too_large else close_protocol)) orelse return;
            switch (frame.opcode) {
                .ping => self.writeFrame(session, .pong, frame.payload),
                .pong => {},
                .close => {
                    self.writeFrame(session, .close, frame.payload[0..@min(frame.payload.len, 2)]);
                    stream.close();
                    return;
                },
                .text, .binary, .continuation => {
                    const opcode = if (frame.opcode == .continuation) session.fragment_opcode orelse return self.closeSocket(session, close_protocol) else blk: {
                        if (session.fragment_opcode != null) return self.closeSocket(session, close_protocol);
                        break :blk frame.opcode;
                    };
                    if (session.fragments.items.len + frame.payload.len > self.config.max_message_bytes) return self.closeSocket(session, close_too_large);
                    session.fragments.appendSlice(self.allocator, frame.payload) catch return self.closeSocket(session, close_internal);
                    if (!frame.fin) {
                        session.fragment_opcode = opcode;
                        continue;
                    }
                    session.fragment_opcode = null;
                    defer session.fragments.clearRetainingCapacity();
                    // CDP messages are JSON text.
                    if (opcode == .binary) return self.closeSocket(session, close_unsupported);
                    if (!std.unicode.utf8ValidateSlice(session.fragments.items)) return self.closeSocket(session, close_invalid_data);
                    session.last_client_ms = self.config.clock();
                    if (!self.deliver(session)) return self.closeSocket(session, close_policy);
                },
                _ => return self.closeSocket(session, close_protocol),
            }
        }
    }

    /// Hand the reassembled message to the run. False if the run is too far
    /// behind.
    fn deliver(self: *Manager, session: *Session) bool {
        const message = self.allocator.dupe(u8, session.fragments.items) catch return false;
        self.lock();
        defer self.unlock();
        if (session.inbox_bytes + message.len > self.config.max_queued_bytes) {
            self.allocator.free(message);
            return false;
        }
        session.inbox.append(self.allocator, message) catch {
            self.allocator.free(message);
            return false;
        };
        session.inbox_bytes += message.len;
        session.arrived.signal(self.io());
        return true;
    }

    fn writeFrame(self: *Manager, session: *Session, opcode: stream_mod.Opcode, payload: []const u8) void {
        const stream = session.stream orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        stream_mod.appendFrame(&out, self.allocator, opcode, payload) catch return stream.close();
        stream.write(out.items) catch |err| {
            if (err == error.Backpressure) logger_mod.warn("debug", "client_dropped", "a debugger fell too far behind and was disconnected", .{ .tenant_id = session.tenant, .session = &session.id });
            stream.close();
        };
    }

    /// Send a close frame and close the socket; `onClose` follows.
    fn closeSocket(self: *Manager, session: *Session, code: u16) void {
        var payload: [2]u8 = undefined;
        std.mem.writeInt(u16, &payload, code, .big);
        self.writeFrame(session, .close, &payload);
        if (session.stream) |stream| stream.close();
    }

    /// Close the socket without waiting for `onClose`, which will not come.
    fn abandon(self: *Manager, session: *Session, code: u16) void {
        if (session.stream) |stream| {
            self.closeSocket(session, code);
            stream.detach();
        }
        session.stream = null;
        // A stream about to open is closed by `onOpen`.
        if (!session.awaiting_open) session.stream_done = true;
    }

    /// End a session now: close its socket and abort its run. It is freed
    /// once the run has ended.
    fn end(self: *Manager, session: *Session, code: u16, reason: []const u8) void {
        logger_mod.info("debug", "session_closed", "debug session closed", .{ .tenant_id = session.tenant, .session = &session.id, .reason = reason });
        self.abandon(session, code);
        self.lock();
        session.client_gone = true;
        session.arrived.broadcast(self.io());
        self.unlock();
        self.reap(session);
    }

    /// Free the session if its socket is closed and its run has ended or
    /// never started.
    fn reap(self: *Manager, session: *Session) void {
        if (!session.stream_done) return;
        if (session.started) {
            self.lock();
            const ended = session.run_ended;
            self.unlock();
            if (!ended) return;
        }
        for (self.sessions.items, 0..) |item, index| {
            if (item == session) {
                _ = self.sessions.orderedRemove(index);
                break;
            }
        }
        self.release(session);
    }

    /// Wait for the run (or discard it) and free the session.
    fn release(self: *Manager, session: *Session) void {
        if (session.run) |run| {
            if (session.started) _ = run.join() else run.discard();
            session.run = null;
        }
        session.deinit(self.allocator);
    }

    // --- the run's side (run thread) -----------------------------------------------------

    fn onRunEnded(raw: *anyopaque) void {
        const session: *Session = @ptrCast(@alignCast(raw));
        const self = session.manager;
        self.lock();
        session.run_ended = true;
        self.unlock();
        self.wake();
    }

    const channel_vtable = functions.debug.Channel.VTable{ .send = channelSend, .receive = channelReceive, .poll = channelPoll };

    fn sessionOf(context: ?*anyopaque) *Session {
        return @ptrCast(@alignCast(context.?));
    }

    fn channelSend(context: ?*anyopaque, message: []const u8) functions.debug.channel.Error!void {
        const session = sessionOf(context);
        const self = session.manager;
        {
            self.lock();
            defer self.unlock();
            if (session.client_gone) return error.Closed;
            if (session.outbox_bytes + message.len > self.config.max_queued_bytes) {
                // The client stopped reading: give up on it.
                session.client_gone = true;
                return error.Closed;
            }
            const copy = try self.allocator.dupe(u8, message);
            session.outbox.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                return error.OutOfMemory;
            };
            session.outbox_bytes += copy.len;
        }
        self.wake();
    }

    fn channelReceive(context: ?*anyopaque, allocator: std.mem.Allocator) functions.debug.channel.Error![]u8 {
        const session = sessionOf(context);
        const self = session.manager;
        self.lock();
        defer self.unlock();
        while (session.inbox.items.len == 0 and !session.client_gone) session.arrived.waitUncancelable(self.io(), &self.mutex);
        return (try self.take(allocator, session)) orelse error.Closed;
    }

    fn channelPoll(context: ?*anyopaque, allocator: std.mem.Allocator) functions.debug.channel.Error!?[]u8 {
        const session = sessionOf(context);
        const self = session.manager;
        self.lock();
        defer self.unlock();
        return self.take(allocator, session);
    }

    /// The oldest client message, copied into `allocator`. Lock held.
    fn take(self: *Manager, allocator: std.mem.Allocator, session: *Session) functions.debug.channel.Error!?[]u8 {
        if (session.client_gone) return error.Closed;
        if (session.inbox.items.len == 0) return null;
        const message = session.inbox.items[0];
        const copy = try allocator.dupe(u8, message);
        _ = session.inbox.orderedRemove(0);
        session.inbox_bytes -= message.len;
        self.allocator.free(message);
        return copy;
    }

    // --- loop callbacks ---------------------------------------------------------------

    /// Write the runs' messages; close the sockets of runs that ended.
    pub fn flush(self: *Manager) void {
        var index: usize = 0;
        while (index < self.sessions.items.len) {
            const session = self.sessions.items[index];
            self.lock();
            const messages = session.outbox;
            session.outbox = .empty;
            session.outbox_bytes = 0;
            const ended = session.run_ended;
            self.unlock();
            defer {
                for (messages.items) |message| self.allocator.free(message);
                var list = messages;
                list.deinit(self.allocator);
            }
            for (messages.items) |message| self.writeFrame(session, .text, message);
            if (ended and session.started) {
                // The run said how it ended; nothing more will come.
                self.abandon(session, close_normal);
                self.reap(session);
                continue;
            }
            index += 1;
        }
    }

    /// Close the sessions past a limit.
    pub fn check(self: *Manager, now_ms: i64) void {
        var index: usize = 0;
        while (index < self.sessions.items.len) {
            const session = self.sessions.items[index];
            const reason: ?[]const u8 = if (now_ms >= session.expires_at_ms)
                "session_timeout"
            else if (now_ms - session.last_client_ms >= self.config.idle_ms)
                "idle_timeout"
            else
                null;
            const before = self.sessions.items.len;
            if (reason) |why| {
                if (!session.stream_done or !session.client_gone) self.end(session, close_policy, why);
            } else {
                // A socket that never opened within the session's life
                // is caught by the timeouts above.
                self.reap(session);
            }
            if (self.sessions.items.len == before) index += 1;
        }
    }

    fn onAsync(handle: *uv_mod.Async) void {
        const self = handle.getData(Manager) orelse return;
        self.flush();
    }

    fn onTimer(timer: *uv_mod.Timer) void {
        const self = timer.getData(Manager) orelse return;
        self.flush();
        self.check(self.config.clock());
    }

    fn onAsyncClosed(raw: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
        const handle: *uv_mod.c.uv_async_t = @ptrCast(@alignCast(raw.?));
        std.heap.c_allocator.destroy(handle);
    }

    fn onTimerClosed(raw: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
        const handle: *uv_mod.c.uv_timer_t = @ptrCast(@alignCast(raw.?));
        std.heap.c_allocator.destroy(handle);
    }
};

fn randomHex(out: anytype) void {
    var bytes: [out.len / 2]u8 = undefined;
    std.c.arc4random_buf(&bytes, bytes.len);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}
