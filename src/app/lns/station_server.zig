//! Bounded, single-loop transport for Basic Station protocol 2.
//!
//! Port of lib/basic_station_server/basic_station_server.ml. This file holds
//! the types, certificate credentials and labels; `Service` is the libuv
//! listener.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Bs = @import("../../lib/lorawan/basic_station.zig");

pub const Policy = @import("station_server/policy.zig");
pub const RouterConfig = @import("station_server/router_config.zig");
pub const WssBase = @import("station_server/wss_base.zig");
pub const WebSocket = @import("station_server/websocket.zig");
pub const UpgradeRequest = @import("station_server/upgrade_request.zig");
pub const Service = @import("station_server/service.zig");

/// `log_source`: redacted diagnostics for rejected Station messages.
pub const log_scope = .@"lns.station";

pub const Error = enum {
    connection_limit,
    handshake_timeout,
    invalid_upgrade,
    unauthorized,
    router_mismatch,
    unknown_router,
    unexpected_message,
    unsupported_version,
    malformed_message,
    binary_frame,
    oversized_frame,
    invalid_close,
    invalid_frame,
    transport_error,

    /// `error_label`: the metrics label (the tag name).
    pub fn label(self: Error) []const u8 {
        return @tagName(self);
    }
};

pub const Termination = union(enum) {
    closed,
    peer_eof,
    replaced,
    cancelled,
    rejected: Error,

    /// `termination_label`.
    pub fn label(self: Termination) []const u8 {
        return switch (self) {
            .rejected => |e| e.label(),
            else => @tagName(self),
        };
    }

    pub fn eql(a: Termination, b: Termination) bool {
        return std.meta.eql(a, b);
    }
};

/// A downlink's `diid` must equal the ID used to construct `message`.
pub const Outbound = union(enum) {
    downlink: struct { diid: i64, message: Bs.Dnmsg },
    timesync: Bs.TimesyncResponse,
};

pub const SendError = error{
    Offline,
    TooLate,
    QueueFull,
    PendingFull,
    DuplicateDiid,
    OutboundTooLarge,
};

pub const Outcome = union(enum) {
    confirmed: Bs.Dntxed,
    failed: Termination,
};

/// An authenticated gateway identity. `client_certificate` may only be
/// constructed from a leaf certificate returned by a completed,
/// certificate-validating TLS handshake.
pub const Identity = union(enum) {
    bearer: u64,
    client_certificate: u64,

    pub fn router(self: Identity) u64 {
        return switch (self) {
            inline else => |gateway| gateway,
        };
    }
};

pub const CertificateCredentials = struct {
    /// Fingerprint (64 lowercase hex digits) → gateway EUI.
    entries: std.AutoHashMapUnmanaged([64]u8, u64),

    pub const Row = struct { fingerprint_sha256: []const u8, gateway: u64 };

    pub const CreateError = error{ MalformedFingerprint, DuplicateFingerprint, DuplicateGateway };

    /// The OCaml error message for a `create` failure.
    pub fn message(err: CreateError) []const u8 {
        return switch (err) {
            error.MalformedFingerprint => "Malformed certificate fingerprint",
            error.DuplicateFingerprint => "Duplicate certificate fingerprint",
            error.DuplicateGateway => "Duplicate gateway EUI",
        };
    }

    fn validFingerprint(text: []const u8) bool {
        if (text.len != 64) return false;
        for (text) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        };
        return true;
    }

    /// Fingerprints are exactly 64 lowercase hexadecimal characters.
    /// Rejects duplicate fingerprints and duplicate gateway EUIs. Rows are
    /// checked in order, so the first problem is reported.
    pub fn create(gpa: Allocator, rows: []const Row) (Allocator.Error || CreateError)!CertificateCredentials {
        var self: CertificateCredentials = .{ .entries = .empty };
        errdefer self.deinit(gpa);
        var gateways: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer gateways.deinit(gpa);
        for (rows) |row| {
            if (!validFingerprint(row.fingerprint_sha256)) return error.MalformedFingerprint;
            const key = row.fingerprint_sha256[0..64].*;
            if (self.entries.contains(key)) return error.DuplicateFingerprint;
            if (gateways.contains(row.gateway)) return error.DuplicateGateway;
            try self.entries.put(gpa, key, row.gateway);
            try gateways.put(gpa, row.gateway, {});
        }
        return self;
    }

    pub fn deinit(self: *CertificateCredentials, gpa: Allocator) void {
        self.entries.deinit(gpa);
    }

    pub fn find(self: *const CertificateCredentials, fingerprint_sha256: []const u8) ?Identity {
        if (fingerprint_sha256.len != 64) return null;
        const gateway = self.entries.get(fingerprint_sha256[0..64].*) orelse return null;
        return .{ .client_certificate = gateway };
    }

    /// SHA-256 of the certificate's canonical DER encoding, lowercase hex.
    pub fn fingerprint(der: []const u8) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(der, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// Missing peer certificates are rejected. The certificate (DER) must
    /// already have been verified by TLS before this function is called.
    pub fn authenticate(self: *const CertificateCredentials, peer_certificate_der: ?[]const u8) ?Identity {
        const der = peer_certificate_der orelse return null;
        return self.find(&fingerprint(der));
    }
};

pub const Authentication = union(enum) {
    bearer,
    /// Requires a successfully verified client certificate during TLS.
    client_certificate: *const CertificateCredentials,
};

/// Saturating totals. Recent terminal IDs are retained in a bounded
/// history on each active connection.
pub const ConfirmationCounts = struct {
    unknown: u62 = 0,
    duplicate: u62 = 0,
    expired: u62 = 0,
    cross_gateway: u62 = 0,
};

/// Saturating totals over the lifetime of the listener.
pub const IngressCounts = struct {
    unsupported_messages: u62 = 0,
    rejected_uplinks: u62 = 0,
    dropped_timesync: u62 = 0,
};

/// `count`: saturating increment at `max_int`.
pub fn count(value: u62) u62 {
    return if (value < std.math.maxInt(u62)) value + 1 else value;
}

/// Checks the public discovery endpoint without opening a socket.
pub const validPublicWssBase = WssBase.valid;

test {
    std.testing.refAllDecls(@This());
}

// PORT STATUS
// source: lib/basic_station_server/basic_station_server.ml (+ .mli)
// status: complete — types, `Certificate_credentials` and labels here;
//   the service in station_server/service.zig (framing: websocket.zig,
//   upgrade: upgrade_request.zig, TLS: the lw_uv shim per D6).
// divergences: `Certificate_credentials` takes certificate DER instead of
//   `X509.Certificate.t`, and `create` reports a Zig error (`message` gives
//   the OCaml text); gateway EUIs are `u64`; counters are `u62`
//   (OCaml `max_int` = 2^62 - 1). See service.zig for the service.
