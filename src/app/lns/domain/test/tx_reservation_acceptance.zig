//! Port of test/lns_domain/tx_reservation_acceptance.ml.
//!
//! The OCaml set is immutable; this one is mutated in place, so the test
//! clones where the OCaml test keeps using an older value.

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const domain = @import("../../domain.zig");
const TxReservation = domain.TxReservation;
const Interval = TxReservation.Interval;
const TenantId = domain.TenantId;

fn tenant(value: []const u8) TenantId {
    return TenantId.ofString(value) catch unreachable;
}

fn interval(owner: TenantId, attempt: i64, start: i64, stop: i64) Interval {
    return .{ .start = start, .stop = stop, .tag = .{ .tenant = owner, .attempt = attempt } };
}

fn ofList(capacity: i64, intervals: []const Interval) !TxReservation {
    return switch (try TxReservation.ofList(gpa, capacity, intervals)) {
        .ok => |set| set,
        .err => error.TestUnexpectedResult,
    };
}

fn expectList(expected: []const Interval, set: *const TxReservation) !void {
    const actual = set.toList();
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expect(e.eql(a));
}

fn overlapsAny(occupied: []const Interval, start: i64, stop: i64) bool {
    for (occupied) |i| if (start < i.stop and i.start < stop) return true;
    return false;
}

test "tx reservation acceptance operations" {
    const alpha = tenant("alpha");
    const beta = tenant("beta");
    const first = interval(alpha, 1, 10, 20);
    const adjacent = interval(beta, 1, 20, 30);
    const crossing = interval(beta, 2, 19, 20);
    var both = try ofList(2, &.{ first, adjacent });
    defer both.deinit(gpa);
    {
        var copy = try both.clone(gpa);
        defer copy.deinit(gpa);
        const err = copy.reserve(crossing) orelse return error.TestUnexpectedResult;
        try testing.expect(err == .overlap and err.overlap.tenant.eql(alpha) and err.overlap.attempt == 1);
        try testing.expect(copy.reserve(interval(alpha, 2, 30, 40)).?.eql(.full));
    }
    var only_adjacent = try both.clone(gpa);
    defer only_adjacent.deinit(gpa);
    only_adjacent.release(first.tag);
    try expectList(&.{adjacent}, &only_adjacent);
    {
        var copy = try only_adjacent.clone(gpa);
        defer copy.deinit(gpa);
        try testing.expect(copy.reserve(crossing) == null);
    }
    {
        var pruned = try both.clone(gpa);
        defer pruned.deinit(gpa);
        pruned.prune(20);
        try expectList(&.{adjacent}, &pruned);
    }
    try testing.expectEqual(@as(usize, 2), both.toList().len);
    try testing.expect(only_adjacent.reserve(interval(beta, 1, 30, 40)).?.eql(.duplicate_tag));
    try testing.expect(both.reserve(interval(beta, 3, 1, 1)).?.eql(.invalid_interval));
    try testing.expectError(error.InvalidArgument, TxReservation.ofList(gpa, 0, &.{}));

    // Same seed as the OCaml test, but std.Random, not OCaml's generator.
    var prng: std.Random.DefaultPrng = .init(2 << 16 | 4096);
    const random = prng.random();
    var reservations = try TxReservation.empty(gpa, 32);
    defer reservations.deinit(gpa);
    var attempt: i64 = 1;
    while (attempt <= 2_000) : (attempt += 1) {
        const start = random.intRangeLessThan(i64, 0, 256);
        const stop = start + 1 + random.intRangeLessThan(i64, 0, 24);
        const candidate = interval(alpha, attempt, start, stop);
        var existing: [32]Interval = undefined;
        const before = reservations.toList();
        @memcpy(existing[0..before.len], before);
        if (reservations.reserve(candidate)) |err| switch (err) {
            .overlap => |tag| {
                const found = for (existing[0..before.len]) |i| {
                    if (i.tag.eql(tag) and start < i.stop and i.start < stop) break true;
                } else false;
                if (!found) return error.TestUnexpectedResult;
            },
            .full => try testing.expectEqual(@as(usize, 32), before.len),
            .invalid_interval, .duplicate_tag => return error.TestUnexpectedResult,
        };
        if (@mod(attempt, 17) == 0) reservations.prune(start);
        const list = reservations.toList();
        for (list, 0..) |head, index| {
            for (list[index + 1 ..]) |other| try testing.expect(!(head.start < other.stop and other.start < head.stop));
        }
    }
}

fn checkEarliestFit(set: *const TxReservation, not_before: i64, duration: i64, expected: ?i64) !void {
    const actual = set.earliestFit(not_before, duration);
    if (actual != expected) {
        std.debug.print("start >= {d}, duration {d}: expected {?d}, got {?d}\n", .{ not_before, duration, expected, actual });
        return error.TestUnexpectedResult;
    }
}

test "tx reservation acceptance earliest fit" {
    const alpha = tenant("alpha");
    const beta = tenant("beta");
    var set = try ofList(3, &.{ interval(alpha, 1, 18, 25), interval(alpha, 2, 10, 15), interval(beta, 1, 25, 30) });
    defer set.deinit(gpa);
    try checkEarliestFit(&set, 7, 3, 7);
    try checkEarliestFit(&set, 11, 3, 15);
    try checkEarliestFit(&set, 11, 4, 30);
    try checkEarliestFit(&set, 30, 4, 30);
    try checkEarliestFit(&set, 0, 0, null);
    try checkEarliestFit(&set, 0, -1, null);
    const max_int = std.math.maxInt(i64);
    const latest = max_int - 1;
    try checkEarliestFit(&set, latest, 1, latest);
    try checkEarliestFit(&set, latest, 2, null);
    var blocking = try TxReservation.empty(gpa, 1);
    defer blocking.deinit(gpa);
    try testing.expect(blocking.reserve(interval(alpha, 1, latest, max_int)) == null);
    try checkEarliestFit(&blocking, latest, 1, null);
}

test "tx reservation acceptance earliest fit exhaustive" {
    const alpha = tenant("alpha");
    // Same seed as the OCaml test, but std.Random, not OCaml's generator.
    var prng: std.Random.DefaultPrng = .init(20261201);
    const random = prng.random();
    for (0..500) |_| {
        var set = try TxReservation.empty(gpa, 16);
        defer set.deinit(gpa);
        const attempts = random.intRangeLessThan(i64, 0, 20);
        var attempt: i64 = 1;
        while (attempt <= attempts) : (attempt += 1) {
            const start = random.intRangeLessThan(i64, 0, 100) - 50;
            const length = 1 + random.intRangeLessThan(i64, 0, 15);
            if (set.reserve(interval(alpha, attempt, start, start + length))) |err| switch (err) {
                .overlap, .full => {},
                .invalid_interval, .duplicate_tag => return error.TestUnexpectedResult,
            };
        }
        const occupied = set.toList();
        for (0..20) |_| {
            const not_before = random.intRangeLessThan(i64, 0, 140) - 70;
            const duration = 1 + random.intRangeLessThan(i64, 0, 25);
            // Exhaustive search over this bounded test range checks both
            // that the returned interval fits and that no earlier instant
            // works.
            var first_free = not_before;
            while (overlapsAny(occupied, first_free, first_free + duration)) first_free += 1;
            try checkEarliestFit(&set, not_before, duration, first_free);
        }
    }
}
