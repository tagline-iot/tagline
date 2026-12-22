//! Basic Station TLS and credential loader.
//! Port of `bin/lns/station_listener.ml` startup configuration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("cli/config.zig");
const Credentials = @import("station_credentials.zig");
const Server = @import("station_server.zig");
const Net = @import("../../lib/tcp/stream_listener.zig");
const Bs = @import("../../lib/lorawan/basic_station.zig");

pub const Error = Allocator.Error || error{
    InvalidConfiguration,
    InvalidTlsMaterial,
    TlsUnsupported,
    InvalidCredentials,
    InvalidCertificateMap,
    FileUnavailable,
};

pub const Diagnostic = struct { option: []const u8, message: []const u8 };

pub const Loaded = struct {
    gpa: Allocator,
    config: Server.Service.Config,
    tls: Net.TlsServer,
    credentials: ?Credentials.Credentials,
    certificate_credentials: ?Server.CertificateCredentials,

    pub fn deinit(self: *Loaded) void {
        const gpa = self.gpa;
        self.tls.deinit();
        gpa.free(self.config.bind_address);
        if (self.credentials) |*value| value.deinit(gpa);
        if (self.certificate_credentials) |*value| value.deinit(gpa);
        self.* = undefined;
    }

    /// Base Station callbacks. Runtime.callbacks installs the asynchronous
    /// Store admission request and the uplink ingress handler around these.
    pub fn callbacks(self: *Loaded) Server.Service.Callbacks {
        return .{
            .context = self,
            .authentication = if (self.certificate_credentials) |*map| .{ .client_certificate = map } else .bearer,
            .authenticate = authenticate,
            .router_config = noRouterConfig,
            .submit_uplink = noSubmit,
            .on_message = noMessage,
            .on_outcome = noOutcome,
            .on_close = noClose,
        };
    }

    fn authenticate(context: *anyopaque, bearer: []const u8) ?u64 {
        const self: *Loaded = @ptrCast(@alignCast(context));
        const credentials = if (self.credentials) |*value| value else return null;
        return credentials.authenticate(bearer);
    }

    fn noRouterConfig(_: *anyopaque, _: u64) ?Server.Service.RouterSetup {
        return null;
    }

    fn noSubmit(_: *anyopaque, submission: *Server.Service.Submission) void {
        submission.done();
    }

    fn noMessage(_: *anyopaque, _: u64, _: Bs.Incoming) void {}
    fn noOutcome(_: *anyopaque, _: u64, _: i64, _: Server.Outcome) void {}
    fn noClose(_: *anyopaque, _: ?u64, _: Server.Termination) void {}
};

fn read(gpa: Allocator, path: []const u8, private_file: bool, option: []const u8, diagnostic: *?Diagnostic) Error![]u8 {
    return switch (try Credentials.readFile(gpa, path, private_file, 1_048_576)) {
        .ok => |value| value,
        .err => |message| {
            diagnostic.* = .{ .option = option, .message = message };
            return error.FileUnavailable;
        },
    };
}

fn mapError(diagnostic: *?Diagnostic, message: []const u8) Error {
    diagnostic.* = .{ .option = "--station-client-map", .message = message };
    return error.InvalidCertificateMap;
}

pub fn parseCertificateMap(gpa: Allocator, contents: []const u8, diagnostic: *?Diagnostic) Error!Server.CertificateCredentials {
    var rows: std.ArrayList(Server.CertificateCredentials.Row) = .empty;
    defer rows.deinit(gpa);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (rows.items.len >= 4096) return mapError(diagnostic, "too many credential entries");
        const split = std.mem.indexOfScalar(u8, line, ' ') orelse return mapError(diagnostic, "expected fingerprint and gateway EUI");
        if (split == 0 or split + 1 >= line.len or std.mem.indexOfScalar(u8, line[split + 1 ..], ' ') != null) return mapError(diagnostic, "expected fingerprint and gateway EUI");
        const gateway = @import("domain.zig").Eui64.ofString(line[split + 1 ..]) catch return mapError(diagnostic, "invalid gateway EUI");
        try rows.append(gpa, .{ .fingerprint_sha256 = line[0..split], .gateway = gateway.bits });
    }
    if (rows.items.len == 0) return mapError(diagnostic, "file is empty");
    return Server.CertificateCredentials.create(gpa, rows.items) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => mapError(diagnostic, "duplicate or invalid credential"),
    };
}

/// Read files, validate the TLS identity/key pair and construct the
/// Station listener config. Keep the returned owner alive through shutdown.
pub fn load(gpa: Allocator, station: Config.StationConfig) Error!Loaded {
    var diagnostic: ?Diagnostic = null;
    return loadWithDiagnostic(gpa, station, &diagnostic);
}

pub fn loadWithDiagnostic(gpa: Allocator, station: Config.StationConfig, diagnostic: *?Diagnostic) Error!Loaded {
    if (!Server.WssBase.valid(station.public_wss_base)) return error.InvalidConfiguration;
    if ((station.client_ca == null) != (station.client_map == null) or
        (station.credentials != null and station.client_ca != null)) return error.InvalidConfiguration;
    const cert = try read(gpa, station.tls_cert, false, "--station-tls-cert", diagnostic);
    defer gpa.free(cert);
    const key = try read(gpa, station.tls_key, true, "--station-tls-key", diagnostic);
    defer gpa.free(key);
    var ca: ?[]u8 = null;
    defer if (ca) |bytes| gpa.free(bytes);
    if (station.client_ca) |path| {
        ca = try read(gpa, path, false, "--station-client-ca", diagnostic);
        const count = Net.TlsServer.certificateCount(ca.?) catch |err| {
            diagnostic.* = .{ .option = "--station-client-ca", .message = "invalid PEM certificates" };
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unsupported => error.TlsUnsupported,
                else => error.InvalidTlsMaterial,
            };
        };
        if (count == 0) {
            diagnostic.* = .{ .option = "--station-client-ca", .message = "no PEM certificates found" };
            return error.InvalidTlsMaterial;
        }
    }
    var tls = Net.TlsServer.init(.{ .cert_pem = cert, .key_pem = key, .client_ca_pem = ca }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => error.TlsUnsupported,
        else => error.InvalidTlsMaterial,
    };
    errdefer tls.deinit();
    const public_host = Server.WssBase.hostname(station.public_wss_base) orelse return error.InvalidConfiguration;
    const public_host_z = try gpa.dupeSentinel(u8, public_host, 0);
    defer gpa.free(public_host_z);
    if (!tls.matchesHost(public_host_z)) {
        diagnostic.* = .{ .option = "--station-tls-cert", .message = "certificate Subject Alternative Name does not match --station-public-uri host" };
        return error.InvalidTlsMaterial;
    }

    var credentials: ?Credentials.Credentials = null;
    errdefer if (credentials) |*value| value.deinit(gpa);
    if (station.credentials) |path| credentials = Credentials.load(gpa, path) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCredentials,
    };

    var certificate_credentials: ?Server.CertificateCredentials = null;
    errdefer if (certificate_credentials) |*value| value.deinit(gpa);
    if (station.client_map) |path| {
        const contents = try read(gpa, path, true, "--station-client-map", diagnostic);
        defer gpa.free(contents);
        certificate_credentials = try parseCertificateMap(gpa, contents, diagnostic);
    }

    const host = try std.fmt.allocPrint(gpa, "{f}", .{station.bind.host});
    defer gpa.free(host);
    const bind_address = try gpa.dupeSentinel(u8, host, 0);
    errdefer gpa.free(bind_address);
    return .{
        .gpa = gpa,
        .config = .{
            .bind_address = bind_address,
            .bind_port = station.bind.port,
            .security = .{ .wss = tls },
            .public_wss_base = station.public_wss_base,
            .mux = station.mux.bits,
            .max_frame_bytes = 16_384,
            .max_connections = 64,
            .outbound_capacity = 32,
            .pending_capacity = 64,
            .handshake_timeout_s = 5,
        },
        .tls = tls,
        .credentials = credentials,
        .certificate_credentials = certificate_credentials,
    };
}

// Ensure callback-facing dependencies remain explicit at the boundary.
// PORT STATUS
// source: bin/lns/station_listener.ml
// status: TLS/key checks, client CA, bearer credentials, certificate map and
//         Station listener limits and public-URI SAN matching are ported.
