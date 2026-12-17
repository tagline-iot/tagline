//! Port of test/lns_domain/join_allocation_test.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const JoinPolicy = domain.JoinPolicy;
const DevAddrAlloc = domain.DevAddrAlloc;
const DevAddr = domain.DevAddr;

test "join allocation dev nonce" {
    const Case = struct { ?i64, i64, JoinPolicy.Error!void };
    for ([_]Case{
        .{ null, 0, {} },
        .{ null, 0xffff, {} },
        .{ 1, 2, {} },
        .{ 2, 2, error.DevNonceNotIncreasing },
        .{ 2, 1, error.DevNonceNotIncreasing },
        .{ 0xfffe, 0xffff, {} },
        .{ 0xffff, 0, error.DevNonceNotIncreasing },
        .{ 0xffff, 0x1_0000, error.DevNonceOutOfRange },
        .{ null, -1, error.DevNonceOutOfRange },
        .{ 0x1_0000, 2, error.DevNonceOutOfRange },
    }) |case| {
        const last_accepted, const received, const expected = case;
        try testing.expectEqual(expected, JoinPolicy.checkDevNonce(last_accepted, received));
    }
}

test "join allocation join nonce" {
    const Case = struct { i64, JoinPolicy.Error!i64 };
    for ([_]Case{
        .{ 0, 1 },
        .{ 1, 2 },
        .{ 0xff_fffe, 0xff_ffff },
        .{ 0xff_ffff, error.JoinNonceExhausted },
        .{ 0x100_0000, error.JoinNonceOutOfRange },
        .{ -1, error.JoinNonceOutOfRange },
    }) |case| {
        const last_allocated, const expected = case;
        try testing.expectEqual(expected, JoinPolicy.nextJoinNonce(last_allocated));
    }
    try testing.expect(JoinPolicy.dl_settings == 0x00 and JoinPolicy.rx_delay == 1 and JoinPolicy.cf_list == null);
}

fn checkCandidate(result: DevAddrAlloc.Error!DevAddrAlloc.Candidate, nwk_addr: i64, next_sequence: i64) !void {
    const candidate = try result;
    try testing.expectEqual(@as(?i64, 0), candidate.dev_addr.nwkId());
    try testing.expectEqual(@as(?i64, nwk_addr), candidate.dev_addr.nwkAddr());
    try testing.expectEqual(next_sequence, candidate.next_sequence);
}

const Never = struct {
    pub fn isInUse(_: Never, _: DevAddr) bool {
        @panic("Invalid sequence probed");
    }
};

const Free = struct {
    pub fn isInUse(_: Free, _: DevAddr) bool {
        return false;
    }
};

const Probes = struct {
    seen: [64]i64 = undefined,
    len: usize = 0,
    all_in_use: bool,

    pub fn isInUse(self: *Probes, address: DevAddr) bool {
        const sequence = address.toInt64();
        self.seen[self.len] = sequence;
        self.len += 1;
        return self.all_in_use or sequence != 31;
    }
};

test "join allocation dev addr" {
    const max_sequence: i64 = 0x01ff_ffff;
    try checkCandidate(DevAddrAlloc.nextCandidate(1), 1, 2);
    try checkCandidate(DevAddrAlloc.nextCandidate(max_sequence), max_sequence, 1);
    for ([_]i64{ std.math.minInt(i64), -1, 0, max_sequence + 1, std.math.maxInt(i64) }) |sequence| {
        try testing.expectError(error.SequenceOutOfRange, DevAddrAlloc.allocate(sequence, Never{}));
    }
    try checkCandidate(DevAddrAlloc.allocate(1, Free{}), 1, 2);

    var expected_probes: [32]i64 = undefined;
    expected_probes[0] = max_sequence;
    for (1..32) |i| expected_probes[i] = @intCast(i);

    var probes: Probes = .{ .all_in_use = false };
    try checkCandidate(DevAddrAlloc.allocate(max_sequence, &probes), 31, 32);
    try testing.expectEqualSlices(i64, &expected_probes, probes.seen[0..probes.len]);

    var exhausted: Probes = .{ .all_in_use = true };
    try testing.expectError(error.AddressExhausted, DevAddrAlloc.allocate(max_sequence, &exhausted));
    try testing.expectEqualSlices(i64, &expected_probes, exhausted.seen[0..exhausted.len]);
}
