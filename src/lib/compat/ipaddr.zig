//! The parts of the OCaml `ipaddr` library (as pinned by the LNS source)
//! that its command lines rely on: `Ipaddr.with_port_of_string` with its
//! exact error messages, and `to_string` (dotted quad; RFC 5952 for IPv6).
//!
//! The parser is a transliteration of ipaddr.ml, including its quirks:
//! octal-looking octets are refused, a full-form IPv6 address followed by
//! ":N" takes N as the port, a short form never does, and decimal numbers
//! wrap like OCaml's 63-bit `int`.

const std = @import("std");

pub const Ip = union(enum) {
    v4: [4]u8,
    v6: [8]u16,

    /// `Ipaddr.to_octets`.
    pub fn octets(self: Ip, buf: *[16]u8) []const u8 {
        switch (self) {
            .v4 => |a| {
                buf[0..4].* = a;
                return buf[0..4];
            },
            .v6 => |g| {
                for (g, 0..) |x, i| std.mem.writeInt(u16, buf[i * 2 ..][0..2], x, .big);
                return buf[0..16];
            },
        }
    }

    /// `Ipaddr.to_string`.
    pub fn format(self: Ip, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .v4 => |a| try w.print("{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }),
            .v6 => |g| try formatV6(w, g),
        }
    }
};

/// The OCaml `int` a decimal port wraps to (63 bits).
pub const WithPort = struct { ip: Ip, port: i64 };

pub const Parsed = union(enum) {
    ok: WithPort,
    /// "Ipaddr: …".
    err: Message,
};

pub const Message = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Message) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Message, comptime fmt: []const u8, args: anytype) void {
        self.len = if (std.fmt.bufPrint(&self.buf, fmt, args)) |t| t.len else |_| self.buf.len;
    }
};

const Failure = error{Parse};

/// `Parse_error (msg, _)`: the message is formatted into `msg`.
const State = struct {
    s: []const u8,
    i: usize = 0,
    msg: Message = .{},

    fn needMore(self: *State) Failure {
        self.msg.set("not enough data", .{});
        return error.Parse;
    }

    fn badChar(self: *State, at: usize) Failure {
        self.msg.set("invalid character '{c}' at {d}", .{ self.s[at], at });
        return error.Parse;
    }

    fn fail(self: *State, comptime text: []const u8) Failure {
        self.msg.set(text, .{});
        return error.Parse;
    }
};

fn digit(c: u8) i64 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => 10 + c - 'a',
        'A'...'F' => 10 + c - 'A',
        else => -1,
    };
}

fn isNumber(base: i64, n: i64) bool {
    return n >= 0 and n < base;
}

/// OCaml 63-bit `int` arithmetic.
fn wrap63(x: i64) i64 {
    return @as(i64, @as(i63, @truncate(x)));
}

fn parseInt(st: *State, base: i64) Failure!i64 {
    if (st.i >= st.s.len) return st.needMore();
    if (!isNumber(base, digit(st.s[st.i]))) return st.badChar(st.i);
    var prev: i64 = 0;
    while (st.i < st.s.len) {
        const k = digit(st.s[st.i]);
        if (!isNumber(base, k)) break;
        st.i += 1;
        prev = wrap63(prev *% base +% k);
    }
    return prev;
}

fn expectChar(st: *State, c: u8) Failure!void {
    if (st.i >= st.s.len) return st.needMore();
    if (st.s[st.i] != c) return st.badChar(st.i);
    st.i += 1;
}

fn expectEnd(st: *State) Failure!void {
    if (st.s.len > st.i) return st.badChar(st.i);
}

fn rejectOctal(st: *State) Failure!void {
    if (st.i + 1 < st.s.len and st.s[st.i] == '0' and isNumber(10, digit(st.s[st.i + 1])))
        return st.fail("octal notation disallowed");
}

fn parseV4(st: *State) Failure![4]u8 {
    var parts: [4]i64 = undefined;
    for (&parts, 0..) |*p, n| {
        if (n > 0) try expectChar(st, '.');
        try rejectOctal(st);
        p.* = try parseInt(st, 10);
    }
    const names = [_][]const u8{ "first", "second", "third", "fourth" };
    for (parts, names) |p, name| if (p & 0xff != p) {
        st.msg.set("{s} octet out of bounds", .{name});
        return error.Parse;
    };
    return .{ @intCast(parts[0]), @intCast(parts[1]), @intCast(parts[2]), @intCast(parts[3]) };
}

fn parseV6(st: *State) Failure![8]u16 {
    const s = st.s;
    var compressed = false;
    if (s.len < st.i + 1) return st.needMore();
    const use_bracket = s[st.i] == '[';
    if (use_bracket) st.i += 1;
    if (s.len < st.i + 2) return st.needMore();
    // Components in reverse order; -1 marks "::".
    var acc: [16]i64 = undefined;
    var n: usize = 0;
    if (s[st.i] == ':') {
        st.i += 1;
        if (s[st.i] == ':') {
            compressed = true;
            st.i += 1;
            acc[0] = -1;
            n = 1;
        } else return st.badChar(st.i);
    }
    var nb: usize = n;
    while (nb < 8 and st.i < s.len) {
        const pos = st.i;
        var probe = st.*;
        const x = parseInt(&probe, 16) catch -1;
        // A wrapped (negative) value also ends the list, as in OCaml.
        st.i = probe.i;
        if (x < 0) break;
        if (nb == 7) {
            acc[n] = x;
            n += 1;
            break;
        }
        if (st.i < s.len and s[st.i] == ':') {
            st.i += 1;
            if (st.i < s.len) {
                if (s[st.i] == ':') {
                    if (compressed) {
                        st.i -= 1;
                        acc[n] = x;
                        n += 1;
                        break;
                    }
                    compressed = true;
                    st.i += 1;
                    acc[n] = x;
                    acc[n + 1] = -1;
                    n += 2;
                    nb += 2;
                    continue;
                } else if (isNumber(16, digit(s[st.i]))) {
                    acc[n] = x;
                    n += 1;
                    nb += 1;
                    continue;
                } else return st.badChar(st.i);
            } else return st.needMore();
        } else if (st.i < s.len and s[st.i] == '.') {
            st.i = pos;
            const v4 = try parseV4(st);
            acc[n] = @as(i64, v4[0]) << 8 | v4[1];
            acc[n + 1] = @as(i64, v4[2]) << 8 | v4[3];
            n += 2;
            break;
        } else {
            acc[n] = x;
            n += 1;
            break;
        }
    }
    // `acc` holds the list in source order; OCaml's is reversed.
    if (n > 8) return st.fail("too many components");
    if (n == 0) return st.needMore();
    const missing: usize = if (compressed)
        8 - (n - 1)
    else if (n != 8)
        return if (st.i < s.len) st.badChar(st.i) else st.needMore()
    else
        0;
    var out: [8]u16 = undefined;
    var index: i64 = 7;
    var k = n;
    while (k > 0) {
        k -= 1;
        const x = acc[k];
        if (x == -1) {
            var m: usize = 0;
            while (m < missing) : (m += 1) {
                out[@intCast(index)] = 0;
                index -= 1;
            }
        } else {
            if (x & 0xffff != x) {
                st.msg.set("component {d} out of bounds", .{index});
                return error.Parse;
            }
            out[@intCast(index)] = @intCast(x);
            index -= 1;
        }
    }
    if (use_bracket) try expectChar(st, ']');
    return out;
}

fn parseIp(st: *State) Failure!Ip {
    if (st.s.len < st.i + 1) return st.needMore();
    if (st.s[0] == '[') return .{ .v6 = try parseV6(st) };
    const pos = st.i;
    if (parseV4(st)) |a| return .{ .v4 = a } else |_| {}
    const v4_msg = st.msg;
    st.i = pos;
    if (parseV6(st)) |g| return .{ .v6 = g } else |_| {}
    const v6_msg = st.msg;
    st.msg.set("not an IPv4 address: {s}\nnot an IPv6 address: {s}", .{ v4_msg.text(), v6_msg.text() });
    return error.Parse;
}

/// `Ipaddr.with_port_of_string ~default s`.
pub fn withPortOfString(default: i64, s: []const u8) Parsed {
    var st: State = .{ .s = s };
    const result = parseWithPort(&st, default) catch {
        var m: Message = .{};
        m.set("Ipaddr: {s}", .{st.msg.text()});
        return .{ .err = m };
    };
    return .{ .ok = result };
}

fn parseWithPort(st: *State, default: i64) Failure!WithPort {
    const ip = try parseIp(st);
    if (st.i < st.s.len and st.s[st.i] == ':') {
        st.i += 1;
        const port = try parseInt(st, 10);
        try expectEnd(st);
        return .{ .ip = ip, .port = port };
    }
    try expectEnd(st);
    return .{ .ip = ip, .port = default };
}

/// RFC 5952 as `Ipaddr.V6.to_buffer`: the first longest run of two or
/// more zero groups becomes "::"; `::ffff:a.b.c.d` keeps the dotted quad.
fn formatV6(w: *std.Io.Writer, g: [8]u16) std.Io.Writer.Error!void {
    if (g[0] == 0 and g[1] == 0 and g[2] == 0 and g[3] == 0 and g[4] == 0 and g[5] == 0xffff) {
        try w.writeAll("::ffff:");
        return w.print("{d}.{d}.{d}.{d}", .{ g[6] >> 8, g[6] & 0xff, g[7] >> 8, g[7] & 0xff });
    }
    // OCaml scans from the last group to the first and keeps the minimum
    // (most negative) run length, ties going to the run seen last in that
    // scan, i.e. the first run in address order.
    var best_start: ?usize = null;
    var best_len: usize = 1;
    var i: usize = 0;
    while (i < 8) {
        if (g[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and g[j] == 0) j += 1;
        if (j - i > best_len) {
            best_len = j - i;
            best_start = i;
        }
        i = j;
    }
    i = 0;
    while (i < 8) {
        if (best_start) |start| if (i == start) {
            try w.writeAll("::");
            i += best_len;
            continue;
        };
        try w.print("{x}", .{g[i]});
        if (i + 1 < 8 and !(best_start != null and i + 1 == best_start.?)) try w.writeAll(":");
        i += 1;
    }
}

// PORT STATUS
// source: ipaddr (opam, as pinned by tagline-lns): `with_port_of_string`,
//   `V4.to_string`, `V6.to_string`
// status: complete for these functions
// divergences: none known (checked against goldens from the OCaml library)
