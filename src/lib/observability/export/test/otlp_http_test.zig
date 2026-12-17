//! Port of test/observability_export/otlp_http_test.ml: the OTLP/HTTP
//! transport on real loopback TCP. Collectors run on a thread with blocking
//! sockets: an HTTP collector that parses the request (head and
//! Content-Length body), raw collectors that reply with bad data or nothing,
//! and a closed port.

const std = @import("std");
const testing = std.testing;
const c = @import("uv_c");
const core = @import("../../../async/async_core.zig");
const Result = @import("../../../result.zig").Result;
const E = @import("../../export.zig");
const otlp_config = E.otlp_config;
const otlp_http = E.otlp_http;
const otlp_json = E.otlp_json;
const posix = std.c;
const uv_runtime = @import("../../../async/uv_runtime.zig");
const O = @import("../../../observability.zig");

const headers = [_]otlp_config.Header{.{ .name = "Authorization", .value = "Bearer synthetic" }};
const body = "{\"resourceSpans\":[]}";

/// A loopback listener on an ephemeral port.
const Listener = struct {
    fd: c_int,
    port: u16,

    fn open() !Listener {
        const fd = posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        if (fd < 0) return error.Socket;
        const one: c_int = 1;
        _ = posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int));
        var addr: posix.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        if (posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) return error.Bind;
        if (posix.listen(fd, 8) != 0) return error.Listen;
        var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
        if (posix.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.Name;
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.port) };
    }

    fn close(self: Listener) void {
        _ = posix.close(self.fd);
    }
};

/// Reads until the blank line ending the head, then `Content-Length` bytes
/// of body when `with_body`. Returns the bytes read.
fn readRequest(fd: c_int, buf: []u8, with_body: bool) []const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const got = posix.read(fd, buf[n..].ptr, buf.len - n);
        if (got <= 0) break;
        n += @intCast(got);
        const end = std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") orelse continue;
        if (!with_body) break;
        const length = headerValue(buf[0..end], "content-length") orelse break;
        const want = std.fmt.parseInt(usize, length, 10) catch break;
        if (n >= end + 4 + want) break;
    }
    return buf[0..n];
}

fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = posix.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

const Seen = struct {
    path: []u8,
    authorization: ?[]u8,
    content_type: ?[]u8,
    body: []u8,
};

/// The HTTP collector: `ok_path` answers 200, anything else 503.
const Collector = struct {
    listener: Listener,
    requests: usize,
    ok_path: []const u8 = "/otlp/v1/traces",
    seen: std.ArrayList(Seen) = .empty,

    fn run(self: *Collector) void {
        for (0..self.requests) |_| {
            const fd = posix.accept(self.listener.fd, null, null);
            if (fd < 0) return;
            defer _ = posix.close(fd);
            var buf: [65536]u8 = undefined;
            const request = readRequest(fd, &buf, true);
            const end = std.mem.indexOf(u8, request, "\r\n\r\n") orelse continue;
            const head = request[0..end];
            const first = head[0 .. std.mem.indexOf(u8, head, "\r\n") orelse head.len];
            var parts = std.mem.splitScalar(u8, first, ' ');
            _ = parts.next();
            const path = parts.next() orelse "";
            const gpa = testing.allocator;
            const dupe = struct {
                fn f(v: ?[]const u8) ?[]u8 {
                    return if (v) |s| testing.allocator.dupe(u8, s) catch null else null;
                }
            }.f;
            self.seen.append(gpa, .{
                .path = gpa.dupe(u8, path) catch return,
                .authorization = dupe(headerValue(head, "authorization")),
                .content_type = dupe(headerValue(head, "content-type")),
                .body = gpa.dupe(u8, request[end + 4 ..]) catch return,
            }) catch return;
            if (std.mem.eql(u8, path, self.ok_path)) {
                writeAll(fd, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
            } else {
                writeAll(fd, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
        }
    }

    fn deinit(self: *Collector) void {
        const gpa = testing.allocator;
        for (self.seen.items) |s| {
            gpa.free(s.path);
            if (s.authorization) |a| gpa.free(a);
            if (s.content_type) |a| gpa.free(a);
            gpa.free(s.body);
        }
        self.seen.deinit(gpa);
    }
};

/// A raw collector that reads the request head and replies `reply`.
const Raw = struct {
    listener: Listener,
    reply: []const u8,

    fn run(self: *Raw) void {
        const fd = posix.accept(self.listener.fd, null, null);
        if (fd < 0) return;
        defer _ = posix.close(fd);
        var buf: [65536]u8 = undefined;
        _ = readRequest(fd, &buf, false);
        writeAll(fd, self.reply);
    }
};

const Outcome = Result(void, otlp_http.Error);

const Waiter = struct {
    send: otlp_http.Send,
    outcome: ?Outcome = null,

    fn onDone(send: *otlp_http.Send, outcome: Outcome) void {
        const self: *Waiter = @fieldParentPtr("send", send);
        self.outcome = outcome;
    }
};

/// `Otlp_http.send` on a private loop, run until the connection closed.
fn post(port: u16, path: []const u8, signal: otlp_json.Signal) !Outcome {
    var text_buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "http://127.0.0.1:{d}{s}", .{ port, path });
    const endpoint = otlp_config.parseEndpoint(text).ok;
    var loop: c.uv_loop_t = undefined;
    if (c.uv_loop_init(&loop) != 0) return error.Uv;
    var cancel: core.Cancel = .{};
    var waiter: Waiter = .{ .send = .{ .on_done = Waiter.onDone, .cancel = &cancel } };
    try otlp_http.start(testing.allocator, &loop, endpoint, &headers, signal, body, &waiter.send);
    try testing.expect(waiter.outcome == null); // never inline
    _ = c.uv_run(&loop, c.UV_RUN_DEFAULT);
    try testing.expectEqual(@as(c_int, 0), c.uv_loop_close(&loop));
    return waiter.outcome orelse error.NoOutcome;
}

fn expect(label: []const u8, expected: Outcome, actual: Outcome) !void {
    const same = switch (expected) {
        .ok => actual == .ok,
        .err => |e| actual == .err and e.eql(actual.err),
    };
    if (!same) {
        std.debug.print("{s}: expected {any}, got {any}\n", .{ label, expected, actual });
        return error.TestUnexpectedResult;
    }
}

test "otlp http collector" {
    var collector: Collector = .{ .listener = try Listener.open(), .requests = 2 };
    defer collector.listener.close();
    defer collector.deinit();
    const thread = try std.Thread.spawn(.{}, Collector.run, .{&collector});
    const traces = post(collector.listener.port, "/otlp", .traces);
    const logs = post(collector.listener.port, "/otlp", .logs);
    thread.join();
    try expect("accepted batch", .ok, try traces);
    try expect("collector overloaded", .{ .err = .{ .status = 503 } }, try logs);
    const seen = collector.seen.items;
    try testing.expectEqual(@as(usize, 2), seen.len);
    try testing.expectEqualStrings("/otlp/v1/traces", seen[0].path);
    try testing.expectEqualStrings("/otlp/v1/logs", seen[1].path);
    try testing.expectEqualStrings("Bearer synthetic", seen[0].authorization.?);
    try testing.expectEqualStrings("application/json", seen[0].content_type.?);
    try testing.expectEqualStrings(body, seen[0].body);
}

fn raw(reply: []const u8) !Outcome {
    var server: Raw = .{ .listener = try Listener.open(), .reply = reply };
    defer server.listener.close();
    const thread = try std.Thread.spawn(.{}, Raw.run, .{&server});
    defer thread.join();
    return post(server.listener.port, "", .traces);
}

test "otlp http raw collectors" {
    try expect("peer closed before a status line", .{ .err = .connection_lost }, try raw(""));
    try expect("not HTTP", .{ .err = .bad_response }, try raw("SSH-2.0-x\r\n"));
    try expect("HTTP 429", .{ .err = .{ .status = 429 } }, try raw("HTTP/1.1 429 Too Many Requests\r\n\r\n"));
    try expect("HTTP/1.0 204", .ok, try raw("HTTP/1.0 204 No Content\r\n\r\n"));
}

test "otlp http closed port" {
    const listener = try Listener.open();
    const port = listener.port;
    listener.close();
    try expect("closed port", .{ .err = .unreachable_ }, try post(port, "", .traces));
}

test "otlp http cancel closes the connection" {
    // A collector that never answers: canceling (the exporter's deadline)
    // closes the connection and `on_done` never runs.
    const listener = try Listener.open();
    defer listener.close();
    var text_buf: [64]u8 = undefined;
    const endpoint = otlp_config.parseEndpoint(try std.fmt.bufPrint(&text_buf, "http://127.0.0.1:{d}", .{listener.port})).ok;
    var loop: c.uv_loop_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.uv_loop_init(&loop));
    var cancel: core.Cancel = .{};
    var waiter: Waiter = .{ .send = .{ .on_done = Waiter.onDone, .cancel = &cancel } };
    try otlp_http.start(testing.allocator, &loop, endpoint, &headers, .traces, body, &waiter.send);
    for (0..20) |_| _ = c.uv_run(&loop, c.UV_RUN_NOWAIT);
    cancel.cancel();
    _ = c.uv_run(&loop, c.UV_RUN_DEFAULT);
    try testing.expectEqual(@as(c_int, 0), c.uv_loop_close(&loop));
    try testing.expect(waiter.outcome == null);
    try testing.expectError(error.Canceled, otlp_http.start(testing.allocator, &loop, endpoint, &headers, .traces, body, &waiter.send));
}

test "otlp http status lines" {
    // `parse_status` edge cases (the OCaml `int_of_string_opt` forms).
    const cases = [_]struct { []const u8, Outcome }{
        .{ "HTTP/1.1 200 OK", .ok },
        .{ "HTTP/1.1 299", .ok },
        .{ "HTTP/1.1 100 Continue", .{ .err = .{ .status = 100 } } },
        .{ "HTTP/1.1 599 x", .{ .err = .{ .status = 599 } } },
        .{ "HTTP/1.1 600 x", .{ .err = .bad_response } },
        .{ "HTTP/1.1 099 x", .{ .err = .bad_response } },
        .{ "HTTP/1.1 0x1 x", .{ .err = .bad_response } },
        .{ "HTTP/1.1 +20 x", .{ .err = .bad_response } },
        .{ "HTTP/1.1  200 x", .{ .err = .bad_response } },
        .{ "HTTP/2 200", .{ .err = .bad_response } },
        .{ "HTTP/1.1", .{ .err = .bad_response } },
        .{ "", .{ .err = .bad_response } },
    };
    for (cases) |case| try expect(case[0], case[1], otlp_http.parseStatus(case[0]));
}

const Ids = struct {
    n: u8 = 0,
    fn now(_: ?*anyopaque) i64 {
        return 0;
    }
    fn fill(ctx: ?*anyopaque, out: []u8) void {
        const self: *Ids = @ptrCast(@alignCast(ctx.?));
        self.n +%= 1;
        @memset(out, self.n);
    }
    fn wall(_: ?*anyopaque) i64 {
        return 1_700_000_000_000_000_000;
    }
};

fn resolved(_: void) O.Fields {
    return .{ .outcome = .succeeded };
}

fn stopped(_: *E.Exporter) void {}

test "otlp http exporter end to end" {
    // The production sender on a libuv loop and clock: one full batch of
    // logs reaches the collector as OTLP/JSON.
    var collector: Collector = .{ .listener = try Listener.open(), .requests = 1, .ok_path = "/otlp/v1/logs" };
    defer collector.listener.close();
    defer collector.deinit();
    const thread = try std.Thread.spawn(.{}, Collector.run, .{&collector});
    var loop: c.uv_loop_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.uv_loop_init(&loop));
    var rt: uv_runtime.Runtime = undefined;
    try rt.init(&loop);
    var text_buf: [64]u8 = undefined;
    const endpoint = otlp_config.parseEndpoint(try std.fmt.bufPrint(&text_buf, "http://127.0.0.1:{d}/otlp", .{collector.listener.port})).ok;
    var metrics: O.Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var sender: E.exporter.OtlpSender = .{ .gpa = testing.allocator, .loop = &loop, .endpoint = endpoint, .headers = &headers };
    const cfg = E.exporter.config(8, 4, 1, 2, 1, null, .info).ok;
    const exporter = try E.Exporter.start(testing.allocator, cfg, .{
        .queue = &rt.queue,
        .clock = rt.clock(),
        .wall = .{ .now = Ids.wall },
        .metrics = &metrics,
        .service = "lns-test",
        .sender = sender.sender(),
    });
    var ids: Ids = .{};
    var source: E.Exporter.Source = .{ .exporter = exporter, .ctx = &ids, .now_ns = Ids.now, .random_bytes = Ids.fill };
    for (0..4) |_| O.log(source.observer(), .info, .gateway_resolve, .empty, {}, resolved);
    var spins: usize = 0;
    while (exporter.stats().exported < 4) : (spins += 1) {
        if (spins > 20_000) {
            std.debug.print("timeout: phase={any} stats={any} seen={d}\n", .{ exporter.phase, exporter.stats(), collector.seen.items.len });
            return error.TestTimeout;
        }
        _ = c.uv_run(&loop, c.UV_RUN_NOWAIT);
        _ = rt.queue.drain();
        _ = posix.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
    }
    thread.join();
    exporter.stop(stopped);
    while (exporter.phase != .stopped) {
        _ = c.uv_run(&loop, c.UV_RUN_NOWAIT);
        _ = rt.queue.drain();
    }
    exporter.destroy();
    rt.close(null);
    _ = c.uv_run(&loop, c.UV_RUN_DEFAULT);
    try testing.expectEqual(@as(c_int, 0), c.uv_loop_close(&loop));
    const seen = collector.seen.items;
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqualStrings("/otlp/v1/logs", seen[0].path);
    try testing.expect(std.mem.startsWith(u8, seen[0].body, "{\"resourceLogs\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"lns-test\"}}]}"));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, seen[0].body, "\"severityText\":\"INFO\""));
}

// PORT STATUS
// source: test/observability_export/otlp_http_test.ml
// status: complete
// divergences: the cohttp-eio collector → a minimal blocking-socket HTTP
//   collector on a thread (head + Content-Length body); adds cancellation
//   and status-line edge cases.
