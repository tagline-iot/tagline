//! Reservation policy for Basic Station TX outcomes.

const Domain = @import("../domain.zig");

pub const ReservationDisposition = enum { retain, release };

pub fn reservationDisposition(outcome: Domain.Attempt.Outcome) ReservationDisposition {
    return switch (outcome) {
        .accepted => .retain,
        .rejected, .timeout => .release,
    };
}

test "Station confirmation retains airtime reservation; failure releases it" {
    const std = @import("std");
    try std.testing.expectEqual(ReservationDisposition.retain, reservationDisposition(.accepted));
    try std.testing.expectEqual(ReservationDisposition.release, reservationDisposition(.{ .rejected = .{ .unknown = "STATION_FAILED" } }));
    try std.testing.expectEqual(ReservationDisposition.release, reservationDisposition(.timeout));
}
