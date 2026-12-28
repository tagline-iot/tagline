//! Pure GWMP gateway session state.
//!
//! Port of lib/lorawan/udp_session.ml. A state machine that sits between
//! the UDP socket and the rest of the network server. It does no I/O: the
//! caller passes in a monotonic timestamp, the datagram's source address and
//! its payload, and performs the returned sends itself.
//!
//! Unlike the OCaml value, the Zig state is mutated in place (`clone` gives
//! an independent copy). Both gateway tables are sized for `max_gateways`
//! at `create`, so `handle` and `downlink` never allocate.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Result = @import("compat").Result;
const Gwmp = @import("gwmp.zig");
const GatewayEui = Gwmp.GatewayEui;

/// A UDP source or destination address: raw IP bytes (4 for IPv4, 16 for
/// IPv6) and a port.
pub const Address = struct {
    bytes: [16]u8,
    len: u8,
    port: u16,

    /// Null unless `ip` is 4 or 16 bytes long and `port` is in `0..65535`.
    pub fn v(ip_bytes: []const u8, port_number: i64) ?Address {
        if (ip_bytes.len != 4 and ip_bytes.len != 16) return null;
        const p = std.math.cast(u16, port_number) orelse return null;
        var a: Address = .{ .bytes = @splat(0), .len = @intCast(ip_bytes.len), .port = p };
        @memcpy(a.bytes[0..ip_bytes.len], ip_bytes);
        return a;
    }

    /// The raw IP bytes, in network order.
    pub fn ip(self: *const Address) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eql(a: Address, b: Address) bool {
        return std.mem.eql(u8, a.ip(), b.ip()) and a.port == b.port;
    }

    /// `"a.b.c.d:port"` for IPv4, `"[h:h:h:h:h:h:h:h]:port"` (uncompressed
    /// lower-case hex groups) for IPv6.
    pub fn format(self: Address, w: *Writer) Writer.Error!void {
        const b = self.bytes;
        if (self.len == 4) return w.print("{d}.{d}.{d}.{d}:{d}", .{ b[0], b[1], b[2], b[3], self.port });
        try w.writeByte('[');
        for (0..8) |g| {
            if (g > 0) try w.writeByte(':');
            try w.print("{x}", .{@as(u16, b[2 * g]) << 8 | b[2 * g + 1]});
        }
        try w.print("]:{d}", .{self.port});
    }
};

/// Monotonic timestamp in nanoseconds. Only differences are meaningful.
pub const Time = i64;

/// EUI, latest PULL_DATA source address and its monotonic timestamp.
pub const ExportEntry = struct { gateway: GatewayEui, address: Address, last_pull: Time };

pub const Counters = struct {
    /// Datagrams passed to `handle`.
    datagrams: u64 = 0,
    /// Datagrams `Gwmp.decode` rejected.
    decode_errors: u64 = 0,
    push_data: u64 = 0,
    pull_data: u64 = 0,
    tx_ack: u64 = 0,
    /// Well-formed packets a server should never receive (PUSH_ACK,
    /// PULL_ACK, PULL_RESP).
    unexpected_packets: u64 = 0,
    /// Recorded with `recordDroppedUplink`.
    uplinks_dropped: u64 = 0,
    /// PULL_DATA not recorded: table full.
    gateway_table_full: u64 = 0,
    /// PUSH_DATA, PULL_DATA and TX_ACK from gateways not on the allowlist.
    rejected_gateways: u64 = 0,
    /// PULL_RESP datagrams built by `downlink`.
    downlinks: u64 = 0,
};

/// Every entry passed to `restore` is counted exactly once.
pub const RestoreStats = struct {
    /// Entries added to (or updated in) the table.
    restored: u64 = 0,
    /// EUIs this session's allowlist rejects.
    not_allowed: u64 = 0,
    /// Older than this session's gateway timeout at `now`.
    stale: u64 = 0,
    /// Did not fit in `max_gateways`.
    over_bound: u64 = 0,
    /// Timestamp later than `now`.
    future: u64 = 0,
    /// Earlier entries for an EUI that appears again.
    duplicates: u64 = 0,
};

/// Data for the rest of the server; `json` borrows from the datagram.
pub const Uplink = union(enum) {
    push_data: struct { gateway: GatewayEui, source: Address, received_at: Time, json: []const u8 },
    tx_ack: struct { gateway: GatewayEui, token: Gwmp.Token, source: Address, received_at: Time, json: []const u8 },
};

/// A datagram ignored because its gateway is not on the allowlist.
pub const Rejection = struct {
    gateway: GatewayEui,
    /// True the first time this EUI is rejected, so the caller can warn once
    /// and log repeats at debug level. At most `max_gateways` rejected EUIs
    /// are remembered; after that, new EUIs are reported with
    /// `first = false`, so a flood of spoofed EUIs cannot grow the state or
    /// the warning log without bound.
    first: bool,
};

/// A PUSH_DATA, PULL_DATA or TX_ACK accepted from a gateway.
pub const Observed = struct {
    gateway: GatewayEui,
    source: Address,
    kind: enum { push_data, pull_data, tx_ack },
};

/// A 4-byte acknowledgement to send back.
pub const Reply = struct { destination: Address, datagram: [4]u8 };

pub const Step = struct {
    /// The datagram to send (OCaml's `replies` list holds at most one).
    reply: ?Reply = null,
    uplink: ?Uplink = null,
    /// Set for every packet accepted from a gateway.
    observed: ?Observed = null,
    /// Set when the datagram was ignored because of the allowlist.
    rejected: ?Rejection = null,
};

pub const DownlinkError = union(enum) {
    /// The gateway is not on the allowlist.
    gateway_not_allowed,
    /// No PULL_DATA has been recorded for the gateway.
    unknown_gateway,
    /// The latest PULL_DATA is older than the gateway timeout.
    stale_gateway: struct { age_ns: i64 },
    empty_payload,
    /// `txpk` JSON longer than `Gwmp.max_json_bytes`.
    payload_too_large: struct { length: usize },

    /// `downlink_error_to_string`.
    pub fn format(self: DownlinkError, w: *Writer) Writer.Error!void {
        switch (self) {
            .gateway_not_allowed => try w.writeAll("gateway is not on the allowlist"),
            .unknown_gateway => try w.writeAll("no PULL_DATA received from gateway"),
            .stale_gateway => |e| try w.print("gateway PULL_DATA is stale ({d} ms old)", .{@divTrunc(e.age_ns, 1_000_000)}),
            .empty_payload => try w.writeAll("empty txpk payload"),
            .payload_too_large => |e| try w.print("txpk payload of {d} bytes exceeds {d}", .{ e.length, Gwmp.max_json_bytes }),
        }
    }
};

/// A PULL_RESP built by `downlink`, encoded into the caller's buffer.
pub const Downlink = struct { destination: Address, datagram: []const u8 };

/// Buffer large enough for any PULL_RESP `downlink` accepts.
pub const DownlinkBuffer = [4 + Gwmp.max_json_bytes]u8;

const Entry = struct { address: Address, last_pull: Time };
const GatewayMap = std.AutoHashMapUnmanaged(GatewayEui, Entry);
const GatewaySet = std.AutoHashMapUnmanaged(GatewayEui, void);

pub const Options = struct {
    /// When given, only these gateways are served; see `handle` and
    /// `downlink`. Without it every gateway is accepted; an empty set rejects
    /// every gateway. GWMP has no authentication, so the allowlist only
    /// checks the EUI a datagram claims: it raises the bar against spoofing
    /// but does not prevent it.
    allowlist: ?[]const GatewayEui = null,
    gateway_timeout_ns: i64,
    max_gateways: u32,
};

pub const Session = struct {
    gpa: Allocator,
    gateway_timeout_ns: i64,
    max_gateways: u32,
    allowlist: ?GatewaySet,
    gateways: GatewayMap,
    rejected_seen: GatewaySet,
    next_token: Gwmp.Token = 0,
    counters: Counters = .{},

    /// An empty state.
    ///
    /// - A gateway entry is fresh while
    ///   `now - last_pull_data <= gateway_timeout_ns`; after that it is
    ///   stale and no longer used for downlinks.
    /// - At most `max_gateways` entries are kept. When a PULL_DATA arrives
    ///   from a gateway that is not in a full table, stale entries are
    ///   evicted first; if the table is still full, the new gateway is not
    ///   recorded (its PULL_DATA is still acknowledged) and
    ///   `gateway_table_full` is incremented. Entries that are already
    ///   known keep working, so a flood of unknown EUIs cannot evict fresh
    ///   gateways.
    ///
    /// `error.InvalidArgument` if `gateway_timeout_ns <= 0` or
    /// `max_gateways == 0`.
    pub fn create(gpa: Allocator, o: Options) error{ InvalidArgument, OutOfMemory }!Session {
        if (o.gateway_timeout_ns <= 0 or o.max_gateways == 0) return error.InvalidArgument;
        var s: Session = .{ .gpa = gpa, .gateway_timeout_ns = o.gateway_timeout_ns, .max_gateways = o.max_gateways, .allowlist = null, .gateways = .empty, .rejected_seen = .empty };
        errdefer s.deinit();
        try s.gateways.ensureTotalCapacity(gpa, o.max_gateways);
        try s.rejected_seen.ensureTotalCapacity(gpa, o.max_gateways);
        if (o.allowlist) |list| {
            s.allowlist = .empty;
            for (list) |g| try s.allowlist.?.put(gpa, g, {});
        }
        return s;
    }

    pub fn deinit(self: *Session) void {
        self.gateways.deinit(self.gpa);
        self.rejected_seen.deinit(self.gpa);
        if (self.allowlist) |*a| a.deinit(self.gpa);
        self.* = undefined;
    }

    /// An independent copy (OCaml values are persistent).
    pub fn clone(self: *const Session) Allocator.Error!Session {
        var s = self.*;
        // `clone` sizes for the current count: restore the preallocation.
        s.gateways = try self.gateways.clone(self.gpa);
        errdefer s.gateways.deinit(self.gpa);
        try s.gateways.ensureTotalCapacity(self.gpa, self.max_gateways);
        s.rejected_seen = try self.rejected_seen.clone(self.gpa);
        errdefer s.rejected_seen.deinit(self.gpa);
        try s.rejected_seen.ensureTotalCapacity(self.gpa, self.max_gateways);
        if (self.allowlist) |a| s.allowlist = try a.clone(self.gpa);
        return s;
    }

    /// True without an allowlist, otherwise membership.
    pub fn isAllowed(self: *const Session, gateway: GatewayEui) bool {
        const a = self.allowlist orelse return true;
        return a.contains(gateway);
    }

    pub fn gatewayCount(self: *const Session) usize {
        return self.gateways.count();
    }

    fn isFresh(self: *const Session, now: Time, entry: Entry) bool {
        return now - entry.last_pull <= self.gateway_timeout_ns;
    }

    /// The latest PULL_DATA source address of a gateway, if it is still
    /// fresh at `now`.
    pub fn gatewayAddress(self: *const Session, now: Time, gateway: GatewayEui) ?Address {
        const entry = self.gateways.get(gateway) orelse return null;
        return if (self.isFresh(now, entry)) entry.address else null;
    }

    fn reject(self: *Session, gateway: GatewayEui) Step {
        self.counters.rejected_gateways += 1;
        var first = false;
        if (!self.rejected_seen.contains(gateway) and self.rejected_seen.count() < self.max_gateways) {
            self.rejected_seen.putAssumeCapacity(gateway, {});
            first = true;
        }
        return .{ .rejected = .{ .gateway = gateway, .first = first } };
    }

    fn pruneStale(self: *Session, now: Time) void {
        // Remove in batches, outside the iteration.
        var stale: [64]GatewayEui = undefined;
        while (true) {
            var n: usize = 0;
            var it = self.gateways.iterator();
            while (it.next()) |kv| {
                if (self.isFresh(now, kv.value_ptr.*)) continue;
                stale[n] = kv.key_ptr.*;
                n += 1;
                if (n == stale.len) break;
            }
            for (stale[0..n]) |g| _ = self.gateways.remove(g);
            if (n < stale.len) return;
        }
    }

    /// Adds a gateway not yet in the table, evicting stale entries when it is
    /// full. False when it still does not fit.
    fn insertNew(self: *Session, now: Time, gateway: GatewayEui, entry: Entry) bool {
        if (self.gateways.count() >= self.max_gateways) self.pruneStale(now);
        if (self.gateways.count() >= self.max_gateways) return false;
        self.gateways.putAssumeCapacity(gateway, entry);
        return true;
    }

    fn recordPull(self: *Session, now: Time, source: Address, gateway: GatewayEui) void {
        const entry: Entry = .{ .address = source, .last_pull = now };
        if (self.gateways.getPtr(gateway)) |e| {
            e.* = entry;
        } else if (!self.insertNew(now, gateway, entry)) {
            self.counters.gateway_table_full += 1;
        }
    }

    fn lessEui(_: void, a: ExportEntry, b: ExportEntry) bool {
        return a.gateway.order(b.gateway) == .lt;
    }

    /// Lists the entries that are fresh at `now`: EUI, latest PULL_DATA
    /// source address and the time of that PULL_DATA, in EUI order. Stale
    /// entries are left out. The caller frees the slice with `gpa`.
    pub fn exportEntries(self: *const Session, gpa: Allocator, now: Time) Allocator.Error![]ExportEntry {
        var out: std.ArrayList(ExportEntry) = .empty;
        errdefer out.deinit(gpa);
        var it = self.gateways.iterator();
        while (it.next()) |kv| if (self.isFresh(now, kv.value_ptr.*))
            try out.append(gpa, .{ .gateway = kv.key_ptr.*, .address = kv.value_ptr.address, .last_pull = kv.value_ptr.last_pull });
        std.mem.sort(ExportEntry, out.items, {}, lessEui);
        return out.toOwnedSlice(gpa);
    }

    fn fresherFirst(_: void, a: ExportEntry, b: ExportEntry) bool {
        return a.last_pull > b.last_pull;
    }

    /// Adds `entries` to the gateway table as if each had sent its PULL_DATA
    /// at its timestamp.
    ///
    /// - When an EUI appears more than once, the last entry wins; the
    ///   earlier ones count as `duplicates`.
    /// - Entries the allowlist rejects, entries with a timestamp after `now`
    ///   and entries stale at `now` (judged with this session's timeout) are
    ///   skipped and counted.
    /// - The remaining entries are added freshest first. When the table is
    ///   full, stale entries are evicted as for PULL_DATA; entries that still
    ///   do not fit count as `over_bound`. An entry for an EUI already in the
    ///   table replaces it only if its timestamp is not older.
    /// - Counters, rejected EUIs and the PULL_RESP token are unchanged.
    pub fn restore(self: *Session, now: Time, entries: []const ExportEntry) Allocator.Error!RestoreStats {
        var latest: std.AutoArrayHashMapUnmanaged(GatewayEui, Entry) = .empty;
        defer latest.deinit(self.gpa);
        for (entries) |e| try latest.put(self.gpa, e.gateway, .{ .address = e.address, .last_pull = e.last_pull });
        var stats: RestoreStats = .{ .duplicates = entries.len - latest.count() };
        var candidates: std.ArrayList(ExportEntry) = .empty;
        defer candidates.deinit(self.gpa);
        for (latest.keys(), latest.values()) |gateway, entry| {
            if (!self.isAllowed(gateway)) {
                stats.not_allowed += 1;
            } else if (entry.last_pull > now) {
                stats.future += 1;
            } else if (!self.isFresh(now, entry)) {
                stats.stale += 1;
            } else try candidates.append(self.gpa, .{ .gateway = gateway, .address = entry.address, .last_pull = entry.last_pull });
        }
        // EUI order first (OCaml folds the map), then freshest first
        // (stable), so they win the remaining table slots.
        std.mem.sort(ExportEntry, candidates.items, {}, lessEui);
        std.mem.sort(ExportEntry, candidates.items, {}, fresherFirst);
        for (candidates.items) |c| {
            const entry: Entry = .{ .address = c.address, .last_pull = c.last_pull };
            if (self.gateways.getPtr(c.gateway)) |old| {
                stats.restored += 1;
                if (entry.last_pull >= old.last_pull) old.* = entry;
            } else if (self.insertNew(now, c.gateway, entry)) {
                stats.restored += 1;
            } else {
                stats.over_bound += 1;
            }
        }
        return stats;
    }

    /// Processes one received datagram.
    ///
    /// - PUSH_DATA: reply PUSH_ACK with the same token to `source`; return
    ///   the uplink.
    /// - PULL_DATA: reply PULL_ACK with the same token to `source`; record
    ///   `source` and `now` as the gateway's downlink path.
    /// - TX_ACK: no reply; return it as an uplink.
    /// - Undecodable datagrams count as `decode_errors`; PUSH_ACK, PULL_ACK
    ///   and PULL_RESP count as `unexpected_packets`. Neither gets a reply.
    /// - PUSH_DATA, PULL_DATA and TX_ACK from a gateway not on the allowlist
    ///   get no reply, produce no uplink and leave the gateway table
    ///   untouched. They count as `rejected_gateways` (not as `push_data`,
    ///   `pull_data` or `tx_ack`) and set `rejected`.
    pub fn handle(self: *Session, now: Time, source: Address, datagram: []const u8) Step {
        self.counters.datagrams += 1;
        const packet = switch (Gwmp.decode(datagram)) {
            .ok => |p| p,
            .err => {
                self.counters.decode_errors += 1;
                return .{};
            },
        };
        switch (packet) {
            inline .push_data, .pull_data, .tx_ack => |p| if (!self.isAllowed(p.gateway)) return self.reject(p.gateway),
            else => {},
        }
        switch (packet) {
            .push_data => |p| {
                self.counters.push_data += 1;
                return .{
                    .reply = ack(source, .{ .push_ack = .{ .token = p.token } }),
                    .uplink = .{ .push_data = .{ .gateway = p.gateway, .source = source, .received_at = now, .json = p.json } },
                    .observed = .{ .gateway = p.gateway, .source = source, .kind = .push_data },
                };
            },
            .pull_data => |p| {
                self.counters.pull_data += 1;
                self.recordPull(now, source, p.gateway);
                return .{
                    .reply = ack(source, .{ .pull_ack = .{ .token = p.token } }),
                    .observed = .{ .gateway = p.gateway, .source = source, .kind = .pull_data },
                };
            },
            .tx_ack => |p| {
                self.counters.tx_ack += 1;
                return .{
                    .uplink = .{ .tx_ack = .{ .gateway = p.gateway, .token = p.token, .source = source, .received_at = now, .json = p.json } },
                    .observed = .{ .gateway = p.gateway, .source = source, .kind = .tx_ack },
                };
            },
            .push_ack, .pull_ack, .pull_resp => {
                self.counters.unexpected_packets += 1;
                return .{};
            },
        }
    }

    fn ack(destination: Address, packet: Gwmp.Packet) Reply {
        var r: Reply = .{ .destination = destination, .datagram = undefined };
        var w: Writer = .fixed(&r.datagram);
        Gwmp.write(&w, packet) catch unreachable; // acks are exactly 4 bytes
        return r;
    }

    /// Count an uplink the caller could not deliver (for example, a full
    /// queue).
    pub fn recordDroppedUplink(self: *Session) void {
        self.counters.uplinks_dropped += 1;
    }

    /// Builds a PULL_RESP carrying `txpk_json` for the gateway's fresh
    /// PULL_DATA address, into `buf`. On success the next PULL_RESP token and
    /// the `downlinks` counter advance. The JSON is not validated, only
    /// bounded.
    pub fn downlink(self: *Session, now: Time, gateway: GatewayEui, json: []const u8, buf: *DownlinkBuffer) Result(Downlink, DownlinkError) {
        if (!self.isAllowed(gateway)) return .{ .err = .gateway_not_allowed };
        if (json.len == 0) return .{ .err = .empty_payload };
        if (json.len > Gwmp.max_json_bytes) return .{ .err = .{ .payload_too_large = .{ .length = json.len } } };
        const entry = self.gateways.get(gateway) orelse return .{ .err = .unknown_gateway };
        if (!self.isFresh(now, entry)) return .{ .err = .{ .stale_gateway = .{ .age_ns = now - entry.last_pull } } };
        var w: Writer = .fixed(buf);
        Gwmp.write(&w, .{ .pull_resp = .{ .token = self.next_token, .json = json } }) catch unreachable; // bounded above
        self.next_token +%= 1;
        self.counters.downlinks += 1;
        return .{ .ok = .{ .destination = entry.address, .datagram = w.buffered() } };
    }
};

// PORT STATUS
// source: lib/lorawan/udp_session.ml (+ .mli)
// status: complete
// divergences: the state is mutable (`handle`/`downlink`/`restore` update
//   it; `clone` copies) instead of a persistent value; `create` returns
//   `error.InvalidArgument` for `Invalid_argument` and preallocates both
//   tables so `handle` and `downlink` never allocate; `step.replies` (at
//   most one ack) → `Step.reply`; `downlink` encodes into a caller
//   `DownlinkBuffer`; `export` → `exportEntries` (allocated, EUI order);
//   `Gateway_set` → an allowlist slice at `create`; counters are `u64`.

// Port of test/lorawan/udp_session_test.ml. The Zig session is mutable:
// where the OCaml test reuses an earlier state value, this port `clone`s.
const testing = std.testing;
const gw1 = eui("aa555a0000000101");
const gw2 = eui("aa555a0000000202");
const gw3 = eui("aa555a0000000303");
const gw4 = eui("aa555a0000000404");
const timeout = sec(30);
const FreshOptions = struct { allowlist: ?[]const GatewayEui = null, max_gateways: u32 = 16 };
const sample_txpk = "{\"txpk\":{\"imme\":true,\"data\":\"YA==\"}}";
const rxpk = "{\"rxpk\":[{\"tmst\":1,\"data\":\"QAE=\"}]}";

fn eui(comptime hex: []const u8) GatewayEui {
    return GatewayEui.ofHex(hex).?;
}

fn addr(port: i64) Address {
    return Address.v("\x7f\x00\x00\x01", port).?;
}

fn sec(n: i64) Time {
    return n * 1_000_000_000;
}

fn fresh(o: FreshOptions) !Session {
    return Session.create(testing.allocator, .{ .allowlist = o.allowlist, .gateway_timeout_ns = timeout, .max_gateways = o.max_gateways });
}

/// Encoded datagrams live in a per-test arena.
var dg_buf: [256]u8 = undefined;
var dg_used: usize = 0;

fn encode(p: Gwmp.Packet) []const u8 {
    var w: std.Io.Writer = .fixed(dg_buf[dg_used..]);
    Gwmp.write(&w, p) catch unreachable;
    const out = w.buffered();
    dg_used += out.len;
    if (dg_used > dg_buf.len - 128) dg_used = 0;
    return out;
}

fn pushData(t: Gwmp.Token, gw: GatewayEui) []const u8 {
    return encode(.{ .push_data = .{ .token = t, .gateway = gw, .json = rxpk } });
}

fn pullData(t: Gwmp.Token, gw: GatewayEui) []const u8 {
    return encode(.{ .pull_data = .{ .token = t, .gateway = gw } });
}

fn txAck(gw: GatewayEui) []const u8 {
    return encode(.{ .tx_ack = .{ .token = 7, .gateway = gw, .json = "" } });
}

fn pull(s: *Session, now: Time, source: Address, gw: GatewayEui) void {
    _ = s.handle(now, source, pullData(0x4321, gw));
}

fn expectAddress(expected: ?Address, got: ?Address) !void {
    if (expected) |e| {
        try testing.expect(got != null and got.?.eql(e));
    } else try testing.expect(got == null);
}

fn expectFmt(expected: []const u8, value: anytype) !void {
    var b: [128]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&b, "{f}", .{value}));
}

test "udp session address" {
    try expectFmt("127.0.0.1:1700", addr(1700));
    const v6 = Address.v(&(@as([15]u8, @splat(0)) ++ [_]u8{1}), 9).?;
    try expectFmt("[0:0:0:0:0:0:0:1]:9", v6);
    try testing.expect(Address.v("abc", 1) == null);
    try testing.expect(Address.v("\x7f\x00\x00\x01", 65536) == null);
    try testing.expect(Address.v("\x7f\x00\x00\x01", -1) == null);
    try testing.expect(addr(5).eql(addr(5)));
    try testing.expect(!addr(5).eql(addr(6)));
}

test "udp session create rejects" {
    try testing.expectError(error.InvalidArgument, Session.create(testing.allocator, .{ .gateway_timeout_ns = 0, .max_gateways = 1 }));
    try testing.expectError(error.InvalidArgument, Session.create(testing.allocator, .{ .gateway_timeout_ns = 1, .max_gateways = 0 }));
}

test "udp session push ack" {
    var s = try fresh(.{});
    defer s.deinit();
    const source = addr(40000);
    const step = s.handle(sec(1), source, pushData(0xBEEF, gw1));
    const r = step.reply.?;
    try testing.expect(r.destination.eql(source));
    try testing.expectEqualSlices(u8, "\x02\xBE\xEF\x01", &r.datagram);
    try testing.expect(Gwmp.decode(&r.datagram).ok.eql(.{ .push_ack = .{ .token = 0xBEEF } }));
    const u = step.uplink.?.push_data;
    try testing.expect(u.gateway.eql(gw1) and u.source.eql(source) and u.received_at == sec(1));
    try testing.expect(step.observed.?.kind == .push_data and step.observed.?.gateway.eql(gw1));
    try testing.expectEqualStrings(rxpk, u.json);
    // PUSH_DATA does not open a downlink path.
    try testing.expectEqual(0, s.gatewayCount());
    try testing.expectEqual(1, s.counters.push_data);
}

test "udp session pull ack" {
    var s = try fresh(.{});
    defer s.deinit();
    const source = addr(40001);
    const step = s.handle(sec(1), source, pullData(0x0001, gw1));
    try testing.expect(step.reply.?.destination.eql(source));
    try testing.expectEqualSlices(u8, "\x02\x00\x01\x04", &step.reply.?.datagram);
    try testing.expect(step.uplink == null);
    try expectAddress(source, s.gatewayAddress(sec(1), gw1));
    try testing.expect(step.observed.?.kind == .pull_data and step.observed.?.source.eql(source));
    try testing.expectEqual(1, s.counters.pull_data);
}

test "udp session tx ack" {
    var s = try fresh(.{});
    defer s.deinit();
    const step = s.handle(sec(2), addr(1), txAck(gw1));
    try testing.expect(step.reply == null);
    const u = step.uplink.?.tx_ack;
    try testing.expectEqual(@as(Gwmp.Token, 7), u.token);
    try testing.expectEqualStrings("", u.json);
    try testing.expect(step.observed.?.kind == .tx_ack);
    try testing.expectEqual(1, s.counters.tx_ack);
}

test "udp session refresh and expiry" {
    var s = try fresh(.{});
    defer s.deinit();
    const a1 = addr(50000);
    const a2 = addr(50001);
    pull(&s, sec(0), a1, gw1);
    try expectAddress(a1, s.gatewayAddress(timeout, gw1));
    try expectAddress(null, s.gatewayAddress(timeout + 1, gw1));
    // A new PULL_DATA refreshes the time and replaces the address.
    pull(&s, sec(20), a2, gw1);
    try testing.expectEqual(1, s.gatewayCount());
    try expectAddress(a2, s.gatewayAddress(sec(45), gw1));
    try expectAddress(null, s.gatewayAddress(sec(51), gw1));
    try expectAddress(null, s.gatewayAddress(sec(20), gw2));
}

test "udp session table bound" {
    var s = try fresh(.{ .max_gateways = 2 });
    defer s.deinit();
    pull(&s, sec(0), addr(1), gw1);
    pull(&s, sec(1), addr(2), gw2);
    // Full, and nothing is stale: the new gateway is rejected but acked.
    const step = s.handle(sec(2), addr(3), pullData(0x4321, gw3));
    try testing.expect(step.reply != null);
    try testing.expectEqual(2, s.gatewayCount());
    try expectAddress(null, s.gatewayAddress(sec(2), gw3));
    try expectAddress(addr(1), s.gatewayAddress(sec(2), gw1));
    try testing.expectEqual(1, s.counters.gateway_table_full);
    // Known gateways can still refresh while the table is full.
    pull(&s, sec(25), addr(11), gw2);
    try expectAddress(addr(11), s.gatewayAddress(sec(25), gw2));
    // Once gw1 is stale, a new gateway evicts it.
    pull(&s, sec(31), addr(3), gw3);
    try testing.expectEqual(2, s.gatewayCount());
    try expectAddress(addr(3), s.gatewayAddress(sec(31), gw3));
    try expectAddress(addr(11), s.gatewayAddress(sec(31), gw2));
    try testing.expectEqual(1, s.counters.gateway_table_full);
}

test "udp session downlink" {
    var s = try fresh(.{});
    defer s.deinit();
    var buf: DownlinkBuffer = undefined;
    try testing.expect(s.downlink(sec(0), gw1, sample_txpk, &buf).err == .unknown_gateway);
    // PUSH_DATA alone is not enough.
    _ = s.handle(sec(0), addr(9), pushData(0x1234, gw1));
    try testing.expect(s.downlink(sec(0), gw1, sample_txpk, &buf).err == .unknown_gateway);
    const source = addr(50010);
    pull(&s, sec(0), source, gw1);
    const d = s.downlink(sec(10), gw1, sample_txpk, &buf).ok;
    try testing.expect(d.destination.eql(source));
    const p = Gwmp.decode(d.datagram).ok.pull_resp;
    try testing.expectEqualStrings(sample_txpk, p.json);
    try testing.expectEqual(@as(Gwmp.Token, 0), p.token);
    // OCaml discards the state after this second downlink.
    var copy = try s.clone();
    defer copy.deinit();
    try testing.expectEqual(@as(Gwmp.Token, 1), Gwmp.decode(copy.downlink(sec(10), gw1, sample_txpk, &buf).ok.datagram).ok.token());
    try testing.expectEqual(sec(31), s.downlink(sec(31), gw1, sample_txpk, &buf).err.stale_gateway.age_ns);
    try testing.expect(s.downlink(sec(1), gw1, "", &buf).err == .empty_payload);
    const big: [Gwmp.max_json_bytes + 1]u8 = @splat('x');
    try testing.expectEqual(Gwmp.max_json_bytes + 1, s.downlink(sec(1), gw1, &big, &buf).err.payload_too_large.length);
    try testing.expectEqual(1, s.counters.downlinks);
}

test "udp session counters" {
    var s = try fresh(.{});
    defer s.deinit();
    const src = addr(1);
    for ([_][]const u8{
        "",
        "\x01\x00\x00\x00",
        "\x02\x00\x00\x00short",
        encode(.{ .push_ack = .{ .token = 1 } }),
        encode(.{ .pull_ack = .{ .token = 1 } }),
        encode(.{ .pull_resp = .{ .token = 1, .json = sample_txpk } }),
        pushData(0x1234, gw1),
    }) |d| _ = s.handle(sec(0), src, d);
    s.recordDroppedUplink();
    s.recordDroppedUplink();
    const c = s.counters;
    try testing.expectEqual(7, c.datagrams);
    try testing.expectEqual(3, c.decode_errors);
    try testing.expectEqual(3, c.unexpected_packets);
    try testing.expectEqual(1, c.push_data);
    try testing.expectEqual(2, c.uplinks_dropped);
    // Bad datagrams get no reply and no uplink.
    const step = s.handle(sec(0), src, "\x02");
    try testing.expect(step.reply == null and step.uplink == null);
}

fn firstRejection(gw: GatewayEui, step: Step) !bool {
    const r = step.rejected.?;
    try testing.expect(r.gateway.eql(gw));
    return r.first;
}

test "udp session allowlist" {
    var s = try fresh(.{ .allowlist = &.{gw1} });
    defer s.deinit();
    try testing.expect(s.allowlist != null and s.allowlist.?.count() == 1 and s.allowlist.?.contains(gw1));
    try testing.expect(s.isAllowed(gw1));
    try testing.expect(!s.isAllowed(gw2));
    {
        var open = try fresh(.{});
        defer open.deinit();
        try testing.expect(open.isAllowed(gw2));
    }
    const src = addr(41000);
    // Allowed gateway: every packet type behaves as without an allowlist.
    var step = s.handle(sec(1), src, pushData(0x0A0B, gw1));
    try testing.expectEqualSlices(u8, "\x02\x0A\x0B\x01", &step.reply.?.datagram);
    try testing.expect(step.rejected == null and step.uplink != null);
    step = s.handle(sec(1), src, pullData(0x0C0D, gw1));
    try testing.expectEqualSlices(u8, "\x02\x0C\x0D\x04", &step.reply.?.datagram);
    try testing.expect(step.rejected == null);
    try expectAddress(src, s.gatewayAddress(sec(1), gw1));
    step = s.handle(sec(1), src, txAck(gw1));
    try testing.expect(step.reply == null and step.uplink != null and step.rejected == null);
    // Rejected gateway: no reply, no uplink, no table test_entry, for every type.
    const bad = addr(41001);
    step = s.handle(sec(2), bad, pushData(0x1234, gw2));
    try testing.expect(step.reply == null and step.uplink == null);
    try testing.expect(try firstRejection(gw2, step));
    step = s.handle(sec(2), bad, pullData(0x4321, gw2));
    try testing.expect(step.reply == null and step.uplink == null);
    try testing.expect(!try firstRejection(gw2, step));
    try expectAddress(null, s.gatewayAddress(sec(2), gw2));
    try testing.expectEqual(1, s.gatewayCount());
    step = s.handle(sec(2), bad, txAck(gw2));
    try testing.expect(step.reply == null and step.uplink == null);
    try testing.expect(!try firstRejection(gw2, step));
    // Another unknown EUI gets its own first warning.
    try testing.expect(try firstRejection(gw3, s.handle(sec(2), bad, pushData(0x1234, gw3))));
    // A PULL_DATA claiming gw2 from gw1's address does not touch gw1's test_entry.
    _ = s.handle(sec(3), bad, pullData(0x4321, gw2));
    try expectAddress(src, s.gatewayAddress(sec(3), gw1));
    const c = s.counters;
    try testing.expectEqual(5, c.rejected_gateways);
    try testing.expect(c.push_data == 1 and c.pull_data == 1 and c.tx_ack == 1);
    try testing.expectEqual(8, c.datagrams);
    try testing.expectEqual(0, c.gateway_table_full);
    // Downlinks: allowed gateway works, others are refused up front.
    var buf: DownlinkBuffer = undefined;
    try testing.expect(s.downlink(sec(3), gw1, sample_txpk, &buf) == .ok);
    try testing.expect(s.downlink(sec(3), gw2, sample_txpk, &buf).err == .gateway_not_allowed);
    // An empty allowlist rejects everyone.
    var none = try fresh(.{ .allowlist = &.{} });
    defer none.deinit();
    step = none.handle(0, src, pullData(0x4321, gw1));
    try testing.expect(step.reply == null and step.rejected != null);
}

test "udp session rejection memory bound" {
    // At most max_gateways distinct EUIs get a "first" rejection.
    var s = try fresh(.{ .allowlist = &.{gw1}, .max_gateways = 2 });
    defer s.deinit();
    const src = addr(1);
    var firsts: usize = 0;
    for (0..10) |n| {
        var gw = eui("ff00000000000000");
        gw.bytes[7] = @intCast(n);
        if (s.handle(0, src, pushData(0x1234, gw)).rejected) |r| if (r.first) {
            firsts += 1;
        };
    }
    try testing.expectEqual(2, firsts);
    try testing.expectEqual(10, s.counters.rejected_gateways);
    // The allowed gateway is still served.
    try testing.expect(s.handle(0, src, pullData(0x4321, gw1)).reply != null);
}

fn expectExport(expected: []const ExportEntry, s: *const Session, now: Time) !void {
    const got = try s.exportEntries(testing.allocator, now);
    defer testing.allocator.free(got);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expect(e.gateway.eql(g.gateway) and e.address.eql(g.address) and e.last_pull == g.last_pull);
}

fn exportEntry(gw: GatewayEui, port: i64, t: Time) ExportEntry {
    return .{ .gateway = gw, .address = addr(port), .last_pull = t };
}

test "udp session export restore" {
    var s = try fresh(.{});
    defer s.deinit();
    pull(&s, sec(0), addr(1), gw1);
    pull(&s, sec(10), addr(2), gw2);
    _ = s.handle(sec(10), addr(9), pushData(0x1234, gw3));
    // Only fresh entries are exported, in EUI order.
    const exported = try s.exportEntries(testing.allocator, sec(20));
    defer testing.allocator.free(exported);
    try expectExport(&.{ exportEntry(gw1, 1, sec(0)), exportEntry(gw2, 2, sec(10)) }, &s, sec(20));
    try expectExport(&.{exportEntry(gw2, 2, sec(10))}, &s, sec(31));
    // Round trip into a new session: downlinks work with no PULL_DATA.
    var r = try fresh(.{});
    defer r.deinit();
    try testing.expectEqual(RestoreStats{ .restored = 2 }, try r.restore(sec(20), exported));
    try testing.expectEqual(2, r.gatewayCount());
    try expectExport(exported, &r, sec(20));
    try testing.expectEqual(Counters{}, r.counters);
    var buf: DownlinkBuffer = undefined;
    {
        var r2 = try r.clone();
        defer r2.deinit();
        const d = r2.downlink(sec(20), gw2, sample_txpk, &buf).ok;
        try testing.expect(d.destination.eql(addr(2)));
        try testing.expectEqual(@as(Gwmp.Token, 0), Gwmp.decode(d.datagram).ok.token());
        try testing.expectEqual(1, r2.counters.downlinks);
    }
    // Freshness keeps the original timestamp: gw1 expires at 30 s.
    try testing.expect(r.downlink(sec(31), gw1, sample_txpk, &buf).err == .stale_gateway);
    // Restored entries are refreshed by a later PULL_DATA as usual.
    pull(&r, sec(25), addr(7), gw1);
    try expectAddress(addr(7), r.gatewayAddress(sec(50), gw1));
}

test "udp session restore filters" {
    const entries = [_]ExportEntry{ exportEntry(gw1, 1, sec(5)), exportEntry(gw2, 2, sec(1)), exportEntry(gw3, 3, sec(100)), exportEntry(gw4, 4, sec(9)) };
    // The new session's allowlist applies.
    var r = try fresh(.{ .allowlist = &.{ gw1, gw2, gw3 } });
    defer r.deinit();
    // gw2 (t=1) is stale at 33 with a 30 s timeout; gw3 is in the future.
    try testing.expectEqual(RestoreStats{ .restored = 1, .not_allowed = 1, .stale = 1, .future = 1 }, try r.restore(sec(33), &entries));
    try expectExport(&.{exportEntry(gw1, 1, sec(5))}, &r, sec(33));
    // The new, shorter timeout judges freshness.
    var short = try Session.create(testing.allocator, .{ .gateway_timeout_ns = sec(2), .max_gateways = 16 });
    defer short.deinit();
    try testing.expectEqual(RestoreStats{ .restored = 1, .stale = 1, .future = 2 }, try short.restore(sec(6), &entries));
    // Exactly at the timeout is still fresh, as for PULL_DATA.
    var a = try fresh(.{});
    defer a.deinit();
    try testing.expectEqual(RestoreStats{ .restored = 1 }, try a.restore(sec(31), &.{exportEntry(gw2, 2, sec(1))}));
    // Timestamp equal to now is not from the future.
    var b = try fresh(.{});
    defer b.deinit();
    try testing.expectEqual(RestoreStats{ .restored = 1 }, try b.restore(sec(5), &.{exportEntry(gw1, 1, sec(5))}));
}

test "udp session restore bound and duplicates" {
    const entries = [_]ExportEntry{ exportEntry(gw1, 1, sec(1)), exportEntry(gw2, 2, sec(4)), exportEntry(gw3, 3, sec(3)), exportEntry(gw4, 4, sec(2)) };
    // Freshest first: gw2 and gw3 win the two slots.
    var r = try fresh(.{ .max_gateways = 2 });
    defer r.deinit();
    try testing.expectEqual(RestoreStats{ .restored = 2, .over_bound = 2 }, try r.restore(sec(5), &entries));
    try expectExport(&.{ exportEntry(gw2, 2, sec(4)), exportEntry(gw3, 3, sec(3)) }, &r, sec(5));
    try testing.expectEqual(2, r.gatewayCount());
    // The last test_entry for a duplicate EUI wins, even if it is older.
    var d = try fresh(.{});
    defer d.deinit();
    try testing.expectEqual(RestoreStats{ .restored = 2, .duplicates = 1 }, try d.restore(sec(10), &.{ exportEntry(gw1, 1, sec(9)), exportEntry(gw2, 2, sec(1)), exportEntry(gw1, 5, sec(8)) }));
    try expectAddress(addr(5), d.gatewayAddress(sec(10), gw1));
    // Restoring into a table that already knows a gateway keeps the newer.
    var live = try fresh(.{});
    defer live.deinit();
    pull(&live, sec(8), addr(20), gw1);
    {
        var l = try live.clone();
        defer l.deinit();
        _ = try l.restore(sec(10), &.{exportEntry(gw1, 1, sec(5))});
        try expectAddress(addr(20), l.gatewayAddress(sec(10), gw1));
    }
    _ = try live.restore(sec(10), &.{exportEntry(gw1, 1, sec(9))});
    try expectAddress(addr(1), live.gatewayAddress(sec(10), gw1));
    try testing.expectEqual(1, live.gatewayCount());
    // A full table evicts stale entries for restored ones.
    var full = try fresh(.{ .max_gateways = 1 });
    defer full.deinit();
    pull(&full, sec(0), addr(1), gw1);
    try testing.expectEqual(RestoreStats{ .restored = 1 }, try full.restore(sec(40), &.{exportEntry(gw2, 2, sec(39))}));
    try expectExport(&.{exportEntry(gw2, 2, sec(39))}, &full, sec(40));
    var empty = try fresh(.{});
    defer empty.deinit();
    try testing.expectEqual(RestoreStats{}, try empty.restore(0, &.{}));
    try testing.expectEqual(0, empty.gatewayCount());
}

// PORT STATUS
// source: test/lorawan/udp_session_test.ml
// status: complete
// divergences: mutable session (`clone` where OCaml reuses a state);
//   `Gateway_set` equality → allowlist membership checks.
