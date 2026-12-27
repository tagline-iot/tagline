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
const Result = @import("../../result.zig").Result;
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
