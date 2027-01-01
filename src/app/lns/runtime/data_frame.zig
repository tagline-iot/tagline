//! Decoded and authenticated LoRaWAN uplink data frames.
//! OCaml `lib/lns_runtime/data_frame.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("compat").Result;
const Phy = @import("lorawan").codec.PhyPayload;
const Mac = @import("lorawan").codec.MacCommand;
const Crypto = @import("lorawan").crypto;
const FcntUp = @import("../domain/fcnt_up.zig");
const DevAddr = @import("../domain/dev_addr.zig");

pub const Error = error{ Malformed, Unsupported };

pub const Frame = struct {
    raw: []const u8,
    mic: [4]u8,
    data: Phy.Data(Phy.UplinkFlags),
    is_confirmed: bool,
    sha256: [32]u8,

    pub fn decode(raw: []const u8) Error!Frame {
        const packet = switch (Phy.decode(null, raw)) {
            .err => return error.Malformed,
            .ok => |value| value,
        };
        const mic = packet.mic orelse return error.Unsupported;
        const data, const is_confirmed = switch (packet.payload) {
            .unconfirmed_data_up => |value| .{ value, false },
            .confirmed_data_up => |value| .{ value, true },
            else => return error.Unsupported,
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        return .{ .raw = raw, .mic = mic, .data = data, .is_confirmed = is_confirmed, .sha256 = digest };
    }

    pub fn devAddr(self: Frame) DevAddr {
        return DevAddr.ofInt32(@bitCast(self.data.fhdr.dev_addr));
    }

    pub fn wire(self: Frame) []const u8 {
        return self.raw;
    }

    /// Borrowed from the frame.
    pub fn fingerprint(self: *const Frame) []const u8 {
        return &self.sha256;
    }

    pub fn confirmed(self: Frame) bool {
        return self.is_confirmed;
    }

    pub fn classB(self: Frame) bool {
        return self.data.fhdr.fctrl.flags.class_b;
    }

    /// Reconstructs FCnt32 and verifies MIC using the network session key.
    pub fn authenticate(self: Frame, state: FcntUp.State, network: *const Crypto.Key) ?i64 {
        const low: i64 = self.data.fhdr.fcnt16;
        const fcnt: i64 = switch (state) {
            .uninitialized => low,
            .accepted => |accepted| blk: {
                const current_epoch = accepted.fcnt & 0xffff_0000;
                const candidate = current_epoch | low;
                break :blk if (candidate < accepted.fcnt) candidate + 0x1_0000 else candidate;
            },
        };
        if (fcnt > 0xffff_ffff) return null;
        const message = self.raw[0 .. self.raw.len - 4];
        return switch (Crypto.Mic.verifyUplink(network, self.data.fhdr.dev_addr, @intCast(fcnt), &self.mic, message)) {
            .ok => fcnt,
            .err => null,
        };
    }

    pub fn decide(self: *const Frame, state: FcntUp.State) FcntUp.Decision {
        return FcntUp.decide(state, self.data.fhdr.fcnt16, self.fingerprint());
    }

    pub const Decrypted = struct {
        fopts: Mac.Decoded(Mac.Uplink),
        port0: ?Mac.Decoded(Mac.Uplink),
        application_payload: ?struct { port: u8, bytes: []const u8 },
    };

    pub const DecryptError = union(enum) {
        mac_too_large: Mac.TooLarge,
        reserved_port,
        payload_error: Crypto.Payload.Error,
    };

    /// Decrypts FRMPayload into caller arena memory. FOpts remain cleartext
    /// under LoRaWAN 1.0.4.
    pub fn decrypt(
        self: Frame,
        arena: Allocator,
        fcnt: i64,
        network: *const Crypto.Key,
        application: *const Crypto.Key,
    ) Allocator.Error!Result(Decrypted, DecryptError) {
        const port = self.data.fport;
        if (port) |value| if (value > 223) return .{ .err = .reserved_port };
        const fopts = switch (Mac.decodeUplink(self.data.fhdr.fopts)) {
            .ok => |value| value,
            .err => |err| return .{ .err = .{ .mac_too_large = err } },
        };
        if (port == null) return .{ .ok = .{ .fopts = fopts, .port0 = null, .application_payload = null } };

        const plaintext = try arena.alloc(u8, self.data.frm_payload.len);
        const decrypted = Crypto.Payload.decrypt(
            plaintext,
            .uplink,
            application,
            network,
            self.data.fhdr.dev_addr,
            @intCast(fcnt),
            port.?,
            self.data.frm_payload,
        );
        if (decrypted == .err) return .{ .err = .{ .payload_error = decrypted.err } };
        if (port.? == 0) {
            const commands = switch (Mac.decodeUplink(plaintext)) {
                .ok => |value| value,
                .err => |err| return .{ .err = .{ .mac_too_large = err } },
            };
            return .{ .ok = .{ .fopts = fopts, .port0 = commands, .application_payload = null } };
        }
        return .{ .ok = .{ .fopts = fopts, .port0 = null, .application_payload = .{ .port = port.?, .bytes = plaintext } } };
    }
};

test "the fingerprint of a frame is the digest of its bytes" {
    const raw = "\x80\x01\x00\x01\x26\x00\x01\x00\x01\x02\x03\x04";
    const frame = try Frame.decode(raw);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    try std.testing.expectEqual(@intFromPtr(&frame.sha256), @intFromPtr(frame.fingerprint().ptr));
    try std.testing.expectEqualSlices(u8, &digest, frame.fingerprint());
}
